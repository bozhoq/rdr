"""Identity providers for native Apple sign-in and the Telegram return flow."""
import base64
import gzip
import hashlib
import io
import json
import os
import re
import secrets
import time
from functools import lru_cache
from urllib.error import URLError
from urllib.parse import parse_qs, urlencode, urlsplit
from urllib.request import Request, build_opener, HTTPRedirectHandler

import rider_discovery as accounts

SCHEMA = """
CREATE TABLE IF NOT EXISTS identity_challenges(
 device TEXT NOT NULL, provider TEXT NOT NULL, state TEXT NOT NULL, owner TEXT NOT NULL,
 intent TEXT NOT NULL, nonce TEXT NOT NULL, verifier TEXT NOT NULL, expires INTEGER NOT NULL,
 PRIMARY KEY(device,provider));
CREATE INDEX IF NOT EXISTS identity_expiry ON identity_challenges(expires);
CREATE INDEX IF NOT EXISTS identity_state ON identity_challenges(state);
CREATE TABLE IF NOT EXISTS identity_returns(state TEXT PRIMARY KEY, code TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS apple_credentials(owner TEXT PRIMARY KEY REFERENCES profiles(id) ON DELETE CASCADE,
 token BLOB NOT NULL);
CREATE TABLE IF NOT EXISTS apple_revocations(id TEXT PRIMARY KEY, digest TEXT NOT NULL UNIQUE,
 token BLOB NOT NULL, retry_at INTEGER NOT NULL);
"""
TELEGRAM = "https://oauth.telegram.org"
APPLE = "https://appleid.apple.com"


def apple_ready():
    return all(os.environ.get("RIDER_APPLE_" + part) for part in
               ("CLIENT_ID", "TEAM_ID", "KEY_ID", "KEY_FILE", "TOKEN_KEY"))

def available():
    callback = urlsplit(os.environ.get("RIDER_TELEGRAM_CALLBACK", ""))
    return {
        "apple": apple_ready(),
        "telegram": bool(os.environ.get("RIDER_TELEGRAM_CLIENT_ID") and os.environ.get("RIDER_TELEGRAM_CLIENT_SECRET")
                         and callback.scheme == "https" and callback.hostname and callback.path == "/auth/telegram/callback"
                         and not (callback.query or callback.fragment or callback.username or callback.password)),
    }

def callback(db, query, respond):
    try:
        args = parse_qs(query, max_num_fields=12)
    except ValueError:
        args = {}
    state = args.get("state", [""])[0]
    code = args.get("code", [""])[0]
    valid = (re.fullmatch(r"[A-Za-z0-9_-]{43}", state) and len(code) <= 2048
             and (code or args.get("error")))
    saved = False
    if valid:
        with db:
            saved = db.execute("""INSERT OR IGNORE INTO identity_returns(state, code)
                SELECT state, ? FROM identity_challenges
                WHERE state=? AND provider='telegram' AND expires>?""", (code,state,int(time.time()))).rowcount > 0
            if not saved:
                saved = db.execute("""SELECT 1 FROM identity_returns JOIN identity_challenges USING(state)
                    WHERE state=? AND expires>?""", (state,int(time.time()))).fetchone() is not None
    if saved:
        target = "rider-telegram-login://complete?" + urlencode({"state": state})
        message = "Подтверждение получено." if code else "Вход через Telegram отменён."
        content = (f'<meta http-equiv="refresh" content="1;url={target}">'
                   f'<p>{message}</p><a href="{target}">Вернуться в Rider</a>'
                   '<p>Если ссылка не сработала, открой Rider вручную.</p>')
    else:
        content = '<p>Эта ссылка больше не действует. Начни вход заново в Rider.</p>'
    body = ('<!doctype html><html lang="ru"><meta charset="utf-8">'
            '<meta name="viewport" content="width=device-width, initial-scale=1"><title>Вход в Rider</title>'
            '<style>body{font:17px system-ui;background:#09232b;color:#eefafa;max-width:30rem;'
            'margin:15vh auto;padding:0 1.5rem}a{display:inline-block;color:#09232b;background:#77eee0;'
            'padding:.9rem 1.2rem;border-radius:1rem;font-weight:700;text-decoration:none}</style>'
            '<h1>Rider</h1>' + content).encode("utf-8")
    respond("200 OK" if saved else "400 Bad Request", [
        ("Content-Type","text/html; charset=utf-8"),("Content-Length",str(len(body))),
        ("Cache-Control","no-store"),("Referrer-Policy","no-referrer"),
        ("Content-Security-Policy","default-src 'none'; style-src 'unsafe-inline'; frame-ancestors 'none'")])
    return [body]


class NoProviderRedirect(HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None


def provider_json(request):
    with build_opener(NoProviderRedirect).open(request, timeout=8) as response:
        raw = response.read(65537)
        if len(raw) > 65536:
            raise ValueError("provider response too large")
        if response.headers.get("Content-Encoding", "").lower() == "gzip":
            with gzip.GzipFile(fileobj=io.BytesIO(raw)) as stream:
                raw = stream.read(65537)
        if len(raw) > 65536:
            raise ValueError("provider response too large")
        return json.loads(raw)


@lru_cache(maxsize=4)
def signing_keys(provider, minute):
    import jwt
    uri = APPLE + "/auth/keys" if provider == "apple" else TELEGRAM + "/.well-known/jwks.json"
    return jwt.PyJWKSet.from_dict(provider_json(Request(uri))).keys


def apple_request(path, fields):
    import jwt

    client = os.environ["RIDER_APPLE_CLIENT_ID"]
    now = int(time.time())
    with open(os.environ["RIDER_APPLE_KEY_FILE"], "rb") as key:
        secret = jwt.encode(dict(iss=os.environ["RIDER_APPLE_TEAM_ID"], sub=client, aud=APPLE,
                                 iat=now, exp=now + 300), key.read(), algorithm="ES256",
                            headers={"kid": os.environ["RIDER_APPLE_KEY_ID"]})
    request = Request(APPLE + "/auth/" + path,
                      data=urlencode(dict(client_id=client, client_secret=secret, **fields)).encode())
    if path == "revoke":
        with build_opener(NoProviderRedirect).open(request, timeout=8):
            return
    return provider_json(request)


def apple_claims(token):
    import jwt

    if not isinstance(token, str) or not 0 < len(token) <= 16384:
        raise ValueError("identity token")
    try:
        header = jwt.get_unverified_header(token)
        if header.get("alg") != "RS256" or not isinstance(header.get("kid"), str):
            raise ValueError("signature algorithm")
        key = next((key for key in signing_keys("apple", int(time.monotonic() // 60))
                    if key.key_id == header["kid"] and key.key_type == "RSA"
                    and key.public_key_use in ("sig", None)), None)
        if key is None:
            raise ValueError("signature key")
        claims = jwt.decode(token, key.key, algorithms=["RS256"], issuer=APPLE,
                            audience=os.environ["RIDER_APPLE_CLIENT_ID"],
                            options={"require": ["iss", "sub", "aud", "iat", "exp"]}, leeway=30)
    except jwt.PyJWTError as error:
        raise ValueError("invalid Apple identity") from error
    if not isinstance(claims["sub"], str) or not 0 < len(claims["sub"]) <= 255:
        raise ValueError("invalid Apple subject")
    return claims


def apple_cipher():
    from cryptography.fernet import Fernet

    return Fernet(os.environ["RIDER_APPLE_TOKEN_KEY"].encode())


def apple_subject(raw, nonce):
    claims = apple_claims(raw.get("identityToken"))
    if claims.get("nonce") != nonce:
        raise ValueError("invalid Apple nonce")
    code = raw.get("code")
    if not isinstance(code, str) or not 0 < len(code) <= 2048:
        raise ValueError("authorization code")
    result = apple_request("token", dict(grant_type="authorization_code", code=code))
    exchanged = apple_claims(result["id_token"])
    if exchanged["sub"] != claims["sub"] or exchanged.get("nonce", nonce) != nonce:
        raise ValueError("authorization code does not match identity")
    refresh = result["refresh_token"]
    if not isinstance(refresh, str) or not 0 < len(refresh) <= 8192:
        raise ValueError("refresh token")
    name = raw.get("name")
    return claims["sub"], (name.strip()[:50] or "Райдер") if isinstance(name, str) else "Райдер", apple_cipher().encrypt(refresh.encode())


def revoke_pending(db):
    if not apple_ready():
        return
    now = int(time.time())
    with db:
        db.execute("BEGIN IMMEDIATE")
        row = db.execute("SELECT id,token FROM apple_revocations WHERE retry_at<=? ORDER BY retry_at LIMIT 1", (now,)).fetchone()
        if row:
            db.execute("UPDATE apple_revocations SET retry_at=? WHERE id=?", (now + 300, row[0]))
    if not row:
        return
    from cryptography.fernet import InvalidToken

    try:
        apple_request("revoke", dict(token=apple_cipher().decrypt(row[1]).decode(), token_type_hint="refresh_token"))
    except (URLError, OSError, KeyError, ValueError, InvalidToken):
        return
    with db:
        db.execute("DELETE FROM apple_revocations WHERE id=?", (row[0],))


def subject(provider, raw, nonce, verifier):
    import jwt
    issuer = TELEGRAM
    client = os.environ["RIDER_TELEGRAM_CLIENT_ID"]
    code = raw.get("code")
    if not isinstance(code,str) or not 0 < len(code) <= 2048:
        raise ValueError("code")
    payload = urlencode(dict(grant_type="authorization_code",code=code,code_verifier=verifier,
                             client_id=client,redirect_uri=os.environ["RIDER_TELEGRAM_CALLBACK"])).encode()
    basic = base64.b64encode((client+":"+os.environ["RIDER_TELEGRAM_CLIENT_SECRET"]).encode()).decode()
    token = provider_json(Request(TELEGRAM+"/token", data=payload, headers={"Authorization":"Basic "+basic}))["id_token"]
    if not isinstance(token,str) or not 0 < len(token) <= 16384:
        raise ValueError("token")
    try:
        header = jwt.get_unverified_header(token)
        if header.get("alg") != "RS256" or not isinstance(header.get("kid"), str):
            raise ValueError("signature algorithm")
        key = next((k for k in signing_keys(provider, int(time.monotonic() // 60))
                    if k.key_id == header["kid"] and k.key_type == "RSA" and k.public_key_use in ("sig", None)), None)
        if key is None:
            raise ValueError("signing key")
        claims = jwt.decode(token,key.key,algorithms=["RS256"],audience=client,issuer=issuer,
                            options={"require":["iss","sub","aud","iat","exp"]})
    except jwt.PyJWTError as error:
        raise ValueError("invalid identity") from error
    sub, returned_nonce = claims["sub"], claims.get("nonce")
    if not isinstance(sub,str) or not 0 < len(sub) <= 255:
        raise ValueError("invalid identity subject")
    if "nonce" in claims and (not isinstance(returned_nonce,str) or returned_nonce != nonce):
        raise ValueError("invalid identity nonce")
    name = claims.get("name")
    return sub, (name.strip()[:50] or "Райдер") if isinstance(name,str) else "Райдер"

def handle(db, device, path, raw, ip):
    provider = raw.get("provider")
    if provider not in ("telegram", "apple") or not available()[provider]:
        return "503 Service Unavailable", {"error":"provider unavailable"}
    db.execute("BEGIN IMMEDIATE")
    if accounts.device_revoked(db, device):
        return "410 Gone", {"error": "account deleted"}

    def current_owner():
        row = db.execute("SELECT owner FROM login_devices WHERE device=?", (device,)).fetchone()
        return row[0] if row else device

    owner = current_owner()
    stamp = int(time.time())
    if path.endswith("/start"):
        intent = raw.get("intent")
        if intent not in ("login","link"):
            raise ValueError("intent")
        if intent == "link" and not db.execute("SELECT 1 FROM profiles WHERE id=?", (owner,)).fetchone():
            return "403 Forbidden", {"error":"existing profile required"}
        key = accounts.secret_key(db)
        if not accounts.spend(db,[("oidc:device:"+device,60,1,3600),("oidc:ip:"+accounts.sealed(key,ip),300,1,3600)],stamp):
            return "429 Too Many Requests", {"error":"try later"}
        expired_or_replaced = "expires<=? OR (device=? AND provider=?)"
        db.execute(f"DELETE FROM identity_returns WHERE state IN (SELECT state FROM identity_challenges WHERE {expired_or_replaced})", (stamp,device,provider))
        db.execute(f"DELETE FROM identity_challenges WHERE {expired_or_replaced}", (stamp,device,provider))
        state,nonce,verifier = (secrets.token_urlsafe(32) for _ in range(3))
        db.execute("INSERT INTO identity_challenges VALUES(?,?,?,?,?,?,?,?)",
                   (device,provider,state,owner,intent,nonce,verifier,stamp+600))
        if provider == "apple":
            return "200 OK", dict(state=state, nonce=nonce)
        challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
        url = TELEGRAM+"/auth?"+urlencode(dict(client_id=os.environ["RIDER_TELEGRAM_CLIENT_ID"],
            redirect_uri=os.environ["RIDER_TELEGRAM_CALLBACK"],response_type="code",scope="openid profile",state=state,
            nonce=nonce,code_challenge=challenge,code_challenge_method="S256"))
        return "200 OK", dict(state=state,url=url)

    state = raw.get("state")
    if not isinstance(state,str) or not re.fullmatch(r"[A-Za-z0-9_-]{43}", state):
        raise ValueError("state")
    row = db.execute("""SELECT intent,nonce,verifier,code FROM identity_challenges
        LEFT JOIN identity_returns USING(state)
        WHERE device=? AND provider=? AND owner=? AND state=? AND expires>?""",
        (device,provider,owner,state,stamp)).fetchone()
    if not row:
        return "403 Forbidden",{"error":"start again"}
    intent,nonce,verifier,code = row
    if provider == "telegram" and code is None:
        return "200 OK",{"step":"pending"}
    db.execute("DELETE FROM identity_returns WHERE state=?", (state,))
    db.execute("DELETE FROM identity_challenges WHERE device=? AND provider=?", (device,provider))
    db.commit()
    if provider == "telegram" and not code:
        return "200 OK",{"step":"cancelled"}
    try:
        if provider == "apple":
            sub, name, token = apple_subject(raw, nonce)
        else:
            sub, name = subject(provider, {"code": code}, nonce, verifier)
    except (ValueError,KeyError,TypeError,URLError,OSError,EOFError):
        return "403 Forbidden",{"error":"identity could not be verified"}
    db.execute("BEGIN IMMEDIATE")
    if current_owner()!=owner or accounts.device_revoked(db, device):
        return "409 Conflict",{"error":"account changed"}
    digest = accounts.sealed(accounts.secret_key(db),provider+":"+sub)
    if provider == "apple" and db.execute("SELECT 1 FROM apple_revocations WHERE digest=?", (digest,)).fetchone():
        return "503 Service Unavailable", {"error": "previous Apple account removal in progress"}
    status,result = accounts.complete_login(db,device,owner,provider,digest,intent,name)
    if provider == "apple" and result.get("verified"):
        target = current_owner()
        db.execute("INSERT OR REPLACE INTO apple_credentials VALUES(?,?)", (target, token))
    return status, {"step":"complete"} if result.get("verified") else result
