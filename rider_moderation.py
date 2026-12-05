"""Member safety controls and a private moderation queue."""
import argparse
import json
import os
import re
import sqlite3
import time
import unicodedata
from contextlib import closing
from uuid import UUID

SCHEMA = """
CREATE TABLE IF NOT EXISTS rider_blocks(
 owner TEXT NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
 target TEXT NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
 PRIMARY KEY(owner, target));
CREATE INDEX IF NOT EXISTS rider_blocks_target ON rider_blocks(target, owner);
CREATE TABLE IF NOT EXISTS rider_suspensions(
 owner TEXT PRIMARY KEY REFERENCES profiles(id) ON DELETE CASCADE);
CREATE TABLE IF NOT EXISTS rider_reports(
 id INTEGER PRIMARY KEY, reporter TEXT NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
 author TEXT NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
 kind TEXT NOT NULL, subject TEXT NOT NULL, reason TEXT NOT NULL, detail TEXT NOT NULL,
 created REAL NOT NULL, status TEXT NOT NULL DEFAULT 'pending', UNIQUE(reporter,kind,subject));
CREATE INDEX IF NOT EXISTS rider_reports_queue ON rider_reports(status, created);
"""

# Table/column identifiers stay on the server. Each row is read fresh for review.
SUBJECTS = {
    "profile": ("profiles", "id", "id", "json_extract(document,'$.name') || ' ' || coalesce(json_extract(document,'$.bio'),'')"),
    "post": ("posts", "id", "owner", "caption"),
    "comment": ("post_comments", "id", "author", "body"),
    "story": ("stories", "id", "owner", "caption"),
    "message": ("direct_messages", "id", "sender", "body"),
}
REASONS = {"abuse", "spam", "sexual", "violence", "other"}
TEXT_FILTER = re.compile(r"\b(?:убью тебя|убей себя|kill yourself|i will kill you)\b")


def text_allowed(*values):
    extra = os.environ.get("RIDER_MODERATION_TERMS", "").split("|")
    for value in values:
        if not value:
            continue
        clean = unicodedata.normalize("NFKC", value).casefold()
        clean = "".join(ch for ch in clean if unicodedata.category(ch) != "Cf")
        clean = " ".join(clean.split())
        if TEXT_FILTER.search(clean) or any(term.strip() and re.search(
                r"\b" + re.escape(term.strip().casefold()) + r"\b", clean) for term in extra):
            return False
    return True


def viewer_scope(db, owner):
    """Keep block visibility consistent across existing public profile queries."""
    db.create_function("rider_viewer", 0, lambda: owner, deterministic=True)
    db.executescript("""
        CREATE TEMP VIEW hidden_riders AS
          SELECT target AS id FROM main.rider_blocks WHERE owner=rider_viewer()
          UNION SELECT owner AS id FROM main.rider_blocks WHERE target=rider_viewer()
          UNION SELECT owner AS id FROM main.rider_suspensions;
        CREATE TEMP VIEW public_profiles AS
          SELECT id,document FROM main.public_profiles WHERE id NOT IN (SELECT id FROM hidden_riders);
        CREATE TEMP VIEW public_stats_profiles AS
          SELECT id,document FROM main.public_stats_profiles WHERE id NOT IN (SELECT id FROM hidden_riders);
    """)


def hidden(db, target):
    return db.execute("SELECT 1 FROM hidden_riders WHERE id=?", (target,)).fetchone() is not None


def actor_of(db, kind, key, viewer):
    if kind == "message":
        query = """SELECT sender FROM direct_messages m WHERE id=? AND recipient=?
            AND NOT EXISTS(SELECT 1 FROM message_hides h WHERE h.owner=m.recipient AND h.message=m.id)
            AND sender NOT IN (SELECT id FROM hidden_riders)"""
        args = (key, viewer)
    elif kind == "comment":
        query = """SELECT c.author FROM post_comments c JOIN public_profiles p ON p.id=c.author
            JOIN posts s ON s.id=c.post JOIN public_profiles src ON src.id=s.owner WHERE c.id=?"""
        args = (key,)
    elif kind == "profile":
        query = "SELECT id FROM public_profiles WHERE id=?"
        args = (key,)
    else:
        table = SUBJECTS[kind][0]
        query = f"SELECT s.owner FROM {table} s JOIN public_profiles p ON p.id=s.owner WHERE s.id=?"
        args = (key,)
        if kind == "story":
            query += " AND s.created>?"
            args += (time.time() - 86400,)
    row = db.execute(query, args).fetchone()
    return row[0] if row else None


def handle(db, owner, path, method, raw):
    if not db.execute("SELECT 1 FROM profiles WHERE id=?", (owner,)).fetchone():
        return "403 Forbidden", {"error": "sign in first"}
    if (path, method) == ("/safety/blocks", "GET"):
        rows = db.execute("""SELECT p.id,json_extract(p.document,'$.name'),json_extract(p.document,'$.username')
            FROM rider_blocks b JOIN profiles p ON p.id=b.target WHERE b.owner=? ORDER BY 2,1""", (owner,))
        return "200 OK", [dict(id=id, name=name, username=username) for id, name, username in rows]
    if (match := re.fullmatch(r"/safety/blocks/([0-9a-f]{64})", path)) and method in ("PUT", "DELETE"):
        target = match[1]
        db.execute("BEGIN IMMEDIATE")
        if owner == target or not db.execute("SELECT 1 FROM profiles WHERE id=?", (target,)).fetchone():
            return "404 Not Found", {"error": "unknown rider"}
        if method == "PUT":
            db.execute("INSERT OR IGNORE INTO rider_blocks VALUES(?,?)", (owner, target))
            db.execute("DELETE FROM follows WHERE (owner=? AND target=?) OR (owner=? AND target=?)",
                       (owner, target, target, owner))
            db.execute("DELETE FROM rider_alert_events WHERE (owner=? AND actor=?) OR (owner=? AND actor=?)",
                       (owner, target, target, owner))
            for table in ("sos_outbox", "sos_responses"):
                db.execute(f"""DELETE FROM {table} WHERE
                    (receiver=? AND incident IN (SELECT id FROM sos_incidents WHERE owner=?)) OR
                    (receiver=? AND incident IN (SELECT id FROM sos_incidents WHERE owner=?))""",
                           (owner, target, target, owner))
        else:
            db.execute("DELETE FROM rider_blocks WHERE owner=? AND target=?", (owner, target))
        return "200 OK", {"blocked": method == "PUT"}
    if (path, method) != ("/safety/reports", "POST"):
        return "404 Not Found", {"error": "unknown safety action"}
    kind, reason, detail, subject = (raw.get(key) for key in ("kind", "reason", "detail", "subject"))
    if kind not in SUBJECTS or reason not in REASONS or not isinstance(subject, str) or not isinstance(detail, str) or len(detail) > 500:
        raise ValueError("report fields")
    if kind == "profile":
        if not re.fullmatch(r"[0-9a-f]{64}", subject):
            raise ValueError("report subject")
    else:
        subject = str(UUID(subject))
    db.execute("BEGIN IMMEDIATE")
    author = actor_of(db, kind, subject, owner)
    if not author or author == owner:
        return "404 Not Found", {"error": "content unavailable"}
    if db.execute("SELECT 1 FROM rider_reports WHERE reporter=? AND kind=? AND subject=?", (owner, kind, subject)).fetchone():
        return "200 OK", {"reported": True}
    now = time.time()
    if db.execute("SELECT count(*) FROM rider_reports WHERE reporter=? AND created>=?", (owner, now - 3600)).fetchone()[0] >= 20:
        return "429 Too Many Requests", {"error": "too many reports"}
    db.execute("INSERT INTO rider_reports(reporter,author,kind,subject,reason,detail,created) VALUES(?,?,?,?,?,?,?)",
               (owner, author, kind, subject, reason, detail.strip(), now))
    return "200 OK", {"reported": True}


def main():
    parser = argparse.ArgumentParser(description="Review Rider reports using the private server database")
    parser.add_argument("action", choices=("list", "show", "media", "dismiss", "remove", "suspend", "restore"))
    parser.add_argument("id", type=int, nargs="?")
    parser.add_argument("--output", help="New local file for reported media")
    args = parser.parse_args()
    from rider_community import SCHEMA as COMMUNITY_SCHEMA
    from rider_discovery import SCHEMA as EVENTS_SCHEMA

    with closing(sqlite3.connect(os.environ["RIDER_DB"], timeout=5)) as db, db:
        db.row_factory = sqlite3.Row
        db.execute("PRAGMA foreign_keys=ON")
        db.executescript(COMMUNITY_SCHEMA + EVENTS_SCHEMA + SCHEMA)
        if args.action == "list":
            rows = db.execute("SELECT id,kind,reason,created FROM rider_reports WHERE status='pending' ORDER BY created LIMIT 100")
            print(json.dumps([dict(row) for row in rows], ensure_ascii=False, indent=2))
            return
        db.execute("BEGIN IMMEDIATE")
        report = db.execute("SELECT * FROM rider_reports WHERE id=?", (args.id,)).fetchone()
        if not report:
            parser.error("unknown report ID")
        table, key, _, excerpt = SUBJECTS[report["kind"]]
        subject = report["subject"]
        if args.action == "show":
            row = db.execute(f"SELECT {excerpt} FROM {table} WHERE {key}=?", (subject,)).fetchone()
            print(json.dumps({**dict(report), "content": row[0] if row else None}, ensure_ascii=False, indent=2))
            return
        if args.action == "media":
            queries = {
                "post": "SELECT coalesce(m.video,p.photo) FROM posts p LEFT JOIN post_media m ON m.post=p.id WHERE p.id=?",
                "story": "SELECT coalesce(video,photo) FROM stories WHERE id=?",
                "message": "SELECT data FROM message_attachments WHERE message=?",
            }
            query = queries.get(report["kind"])
            row = db.execute(query, (subject,)).fetchone() if query else None
            if not args.output or not row or not row[0]:
                parser.error("media and --output are required")
            fd = os.open(args.output, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            with os.fdopen(fd, "wb") as file:
                file.write(row[0])
            return
        if args.action == "remove":
            if report["kind"] == "profile":
                parser.error("use suspend for profiles")
            db.execute(f"DELETE FROM {table} WHERE {key}=?", (subject,))
            db.execute("UPDATE rider_reports SET status='remove' WHERE kind=? AND subject=? AND status='pending'",
                       (report["kind"], subject))
        elif args.action == "suspend":
            db.execute("INSERT OR IGNORE INTO rider_suspensions VALUES(?)", (report["author"],))
        elif args.action == "restore":
            db.execute("DELETE FROM rider_suspensions WHERE owner=?", (report["author"],))
        db.execute("UPDATE rider_reports SET status=? WHERE id=?", (args.action, args.id))


if __name__ == "__main__":
    main()
