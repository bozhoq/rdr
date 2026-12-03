"""Seed a separate Rider database with labeled, fictional activity."""
import argparse
import base64
from contextlib import closing
import hashlib
import io
import json
from pathlib import Path
import sqlite3
import time
from uuid import NAMESPACE_URL, uuid5

import rider_community as service


RIDERS = (
    ("demo_vika", "Вика Ветер · демо", "Твинтип, прыжки и северный ветер. Тестовый профиль с открытой статистикой.", True, True, True, "#087d82"),
    ("demo_sasha", "Саша Лагуна · демо", "Фристайл и поездки за ветром. Тестовый профиль с открытыми рекордами.", True, True, True, "#1458a0"),
    ("demo_mira", "Мира Волна · демо", "Мои каталки видны, личные рекорды скрыты.", True, True, False, "#be5541"),
    ("demo_lesha", "Лёша Бриз · демо", "Рекорды открыты. Подробная статистика закрыта.", True, False, True, "#734caa"),
    ("demo_anya", "Аня Берег · демо", "Проверка полностью закрытого профиля.", False, False, False, "#296a4d"),
)

PLACES = ("Лагуна Дахаб", "Лагуна Ми-Хоа, Фанранг", "Биг-Бей")
KITES = ("Cabrinha Moto X 9 м²", "Duotone Evo 12 м²")
BOARDS = ("North Atmos 136", "Duotone Jaime 139")
POSTS = (
    ("demo_vika", "gallery", "Ветер повернул на север, и наконец пошли ровные прыжки. 🤙"),
    ("demo_sasha", "gallery", "Первый выезд на лагуну. Сравнил два комплекта в почти одинаковый ветер."),
    ("demo_vika", "journal", "На следующей каталке проверю, как доска ведёт себя на порывах."),
    ("demo_mira", "journal", "Сегодня без погони за метрами — просто отличный час на воде 🌊"),
    ("demo_lesha", "gallery", "Поймал новое лучшее зависание к концу сессии."),
    ("demo_anya", "journal", "Эта запись нужна для проверки приватности демо-профиля."),
)


def identity(handle):
    return hashlib.sha256(f"rider-demo/profile/{handle}".encode()).hexdigest()


def entry_id(kind, value):
    return str(uuid5(NAMESPACE_URL, f"rider-demo/{kind}/{value}"))


def artwork(color, variant, cover=False):
    from PIL import Image, ImageDraw

    size = 540 if cover else 240
    canvas = Image.new("RGB", (size, size), color)
    draw = ImageDraw.Draw(canvas)
    # Draw the same original kite motif over different sea and sky palettes.
    draw.ellipse((-size * .32, -size * .32, size * .92, size * .76), fill="#0a304e")
    draw.ellipse((size * .72, size * .17, size * .83, size * .28), fill="#ffca78")
    for offset, tone in ((.64, "#339da8"), (.77, "#0a657e"), (.89, "#103f65")):
        y = size * offset
        draw.polygon([(0, y), (size * .29, y - size * .055), (size * .64, y + size * .04),
                      (size, y - size * .06), (size, size), (0, size)], fill=tone)
    shift = variant % 3 * size * .038
    draw.arc((size * .26 + shift, size * .22, size * .64 + shift, size * .54), 191, 336,
             fill="#fff3d4", width=max(8, size // 20))
    draw.line([(size * .27 + shift, size * .41), (size * .49, size * .62),
               (size * .61 + shift, size * .31)], fill="#fff3d4", width=max(2, size // 105))
    with io.BytesIO() as output:
        canvas.save(output, "JPEG", quality=87, optimize=True)
        return output.getvalue()


def demo_rides(handle, rider_index, now):
    rides = []
    for index, days_ago in enumerate((1, 3, 6, 8, 12, 17, 23, 35, 52, 78, 105, 140)):
        # Two repeated wind directions on the same spot support meaningful comparisons.
        early_group = index < 6
        spot = PLACES[(rider_index + (0 if early_group else index % 3)) % len(PLACES)]
        jumps = 7 + index % 6 + rider_index
        height = round(4.1 + ((index * 3 + rider_index) % 12) * .62 + rider_index * .3, 1)
        rides.append(dict(
            id=entry_id("ride", f"{handle}/{index}"), startedAt=now - days_ago * 86400,
            seconds=1800 + (index % 6) * 540, jumps=jumps, scoringJumps=jumps,
            height=height, airtime=round(height * .32 + .85, 2), distance=round(11 + height * 5.2, 1),
            heightSum=round(jumps * height * .61, 2), spot=spot,
            kite=KITES[(rider_index + (0 if early_group else index % 2)) % 2],
            board=BOARDS[(rider_index + (0 if early_group else index % 2)) % 2],
            windMS=(8.6 if index < 3 else 12.3) + (index % 3) * .15,
            windDirection=45 if index < 3 else 90 if index < 6 else (index % 8) * 45
        ))
    return rides


def prepare_database(db):
    tables = {name for name, in db.execute("SELECT name FROM sqlite_master WHERE type='table'")}
    if tables and "rider_demo_fixture" not in tables:
        raise ValueError("Укажи новую SQLite-базу или базу, ранее созданную этой командой.")
    db.executescript("""
        CREATE TABLE IF NOT EXISTS rider_demo_fixture(version INTEGER NOT NULL);
        INSERT INTO rider_demo_fixture SELECT 1 WHERE NOT EXISTS (SELECT 1 FROM rider_demo_fixture);
    """ + service.SCHEMA + service.rider_discovery.SCHEMA + service.rider_discovery.ACCOUNT_SCHEMA
        + service.rider_sos.SCHEMA + service.rider_identity.SCHEMA)
    db.execute("PRAGMA foreign_keys=ON")


def seed(db, *, now, viewer=None, render=artwork):
    prepare_database(db)
    spot_file = Path(__file__).with_name("WorldKiteSpots.json")
    spots = {spot["name"]: spot for spot in json.loads(spot_file.read_text(encoding="utf-8")) if spot["name"] in PLACES}
    year, start, end = service.season_at(now)
    images = {}
    with db:
        for index, (handle, name, bio, public, stats, records, color) in enumerate(RIDERS):
            owner = identity(handle)
            rides = demo_rides(handle, index, now)
            totals = {key: sum(ride[key] for ride in rides) for key in ("seconds", "jumps")}
            totals.update(sessions=len(rides), height=max(ride["height"] for ride in rides),
                          airtime=max(ride["airtime"] for ride in rides))
            avatar = base64.b64encode(render(color, index)).decode("ascii")
            profile = service.publication(dict(name=name, username=handle, bio=bio, totals=totals, avatar=avatar))
            profile.update(publicProfile=public, statsPublic=stats, recordsPublic=records)
            db.execute("INSERT INTO profiles VALUES(?,?) ON CONFLICT(id) DO UPDATE SET document=excluded.document",
                       (owner, json.dumps(profile)))
            db.execute("INSERT OR IGNORE INTO handles VALUES(?,?)", (handle, owner))
            db.execute("""INSERT INTO rider_public_rides VALUES(?,?)
                       ON CONFLICT(owner) DO UPDATE SET document=excluded.document""",
                       (owner, json.dumps(service.public_ride_rows(rides))))
            scores = service.score_rows([dict(ride, spotID=spots[ride["spot"]]["id"]) for ride in rides])
            service.replace_records(db, owner, scores)
            points = service.activity_points([ride for ride in rides if ride["startedAt"] >= start], start, end, now)
            db.execute("""INSERT INTO season_scores VALUES(?,?,?,?)
                       ON CONFLICT(owner,year) DO UPDATE SET activity_points=excluded.activity_points,
                       generated_at=excluded.generated_at""", (owner, year, points, now))
            if public:
                images[handle] = render(color, index, cover=True)

        for index, (handle, section, caption) in enumerate(POSTS):
            key, owner = entry_id("post", index), identity(handle)
            photo = images[handle] if section == "gallery" else b""
            spot = spots[PLACES[index % len(PLACES)]]
            location = json.dumps({field: spot[field] for field in ("name", "latitude", "longitude")}, ensure_ascii=False)
            db.execute("INSERT OR IGNORE INTO posts VALUES(?,?,?,?,?,?)",
                       (key, owner, now - 7200 * (index + 1), caption, location if photo else None, photo))
            db.execute("INSERT OR IGNORE INTO post_media VALUES(?,?,NULL)", (key, section))
            if photo:
                kit = {"name": "Лагуна", "kite": KITES[index % 2], "board": BOARDS[index % 2]}
                db.execute("INSERT OR IGNORE INTO post_equipment VALUES(?,?)", (key, json.dumps(kit)))
        public_handles = [row[0] for row in RIDERS if row[3]]
        for index, handle in enumerate(public_handles):
            target = public_handles[(index + 1) % len(public_handles)]
            db.execute("INSERT OR IGNORE INTO follows VALUES(?,?)", (identity(handle), identity(target)))
            post = entry_id("post", 1 if handle == "demo_vika" else 0)
            db.execute("INSERT OR IGNORE INTO shakas VALUES(?,?,?)", (post, identity(handle), now - 3000))
            db.execute("INSERT OR IGNORE INTO post_comments VALUES(?,?,?,?,?)",
                       (entry_id("comment", index), post, identity(handle), now - 2940 + index,
                        ("Вот это ветер! 🔥", "На какой доске каталась?", "Спасибо за подсказку по споту!", "Отличный заход 🤙")[index]))
        for index, handle in enumerate(public_handles[:3]):
            db.execute("""INSERT INTO stories VALUES(?,?,?,?,?,NULL)
                       ON CONFLICT(id) DO UPDATE SET created=excluded.created""",
                       (entry_id("story", index), identity(handle), now - 900 * (index + 1),
                        ("Ветер на споте", "Проверяю комплект", "Утро у воды")[index], images[handle]))
        if viewer:
            handle = viewer.removeprefix("@").lower()
            owner = db.execute("SELECT owner FROM handles WHERE username=?", (handle,)).fetchone()
            if owner is None or handle in {row[0] for row in RIDERS}:
                raise ValueError("Сначала войди обычным тестовым аккаунтом на этой базе и укажи его юзернейм.")
            for index, sender in enumerate(public_handles[:3]):
                key = entry_id("message", owner[0] + "/" + sender)
                db.execute("INSERT OR IGNORE INTO direct_messages VALUES(?,?,?,?,?,NULL)",
                           (key, identity(sender), owner[0], now - 1800 + index * 60,
                            ("Привет! Это демо-чат Rider. Попробуй поставить реакцию.",
                             "Как тебе ветер на лагуне? 🌊", "Есть планы на следующую каталку?")[index]))
                db.execute("INSERT OR IGNORE INTO message_reactions VALUES(?,?,?)", (key, identity(sender), "😊"))


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--db", required=True, type=Path, help="A new or existing Rider demo database")
    parser.add_argument("--viewer", help="An existing test username in that database, for seeded conversations")
    args = parser.parse_args()
    try:
        with closing(sqlite3.connect(args.db)) as db:
            seed(db, now=time.time(), viewer=args.viewer)
    except (ValueError, ModuleNotFoundError, sqlite3.Error) as error:
        parser.exit(1, f"{error}\n")
    print(f"{args.db}: {len(RIDERS)} демо-профилей, {len(POSTS)} публикаций и 3 истории")


if __name__ == "__main__":
    main()
