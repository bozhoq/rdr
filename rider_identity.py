"""First-party login challenges for native Apple and Telegram OpenID Connect."""
import base64
import gzip
import hashlib
import io
import hmac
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
"""
TELEGRAM = "https://oauth.telegram.org"
APPLE = "https://appleid.apple.com"

def available():
    callback = urlsplit(os.environ.get("RIDER_TELEGRAM_CALLBACK", ""))
    return {
        "telegram": bool(os.environ.get("RIDER_TELEGRAM_CLIENT_ID") and os.environ.get("RIDER_TELEGRAM_CLIENT_SECRET")
                         and callback.scheme == "https" and callback.hostname and callback.path == "/auth/telegram/callback"
                         and not (callback.query or callback.fragment or callback.username or callback.password)),
        "apple": bool(os.environ.get("RIDER_APPLE_CLIENT_ID")),
    }

def callback(query, respond):
    try:
        args = parse_qs(query, max_num_fields=12)
    except ValueError:
        args = {}
    state = args.get("state", [""])[0]
    if not re.fullmatch(r"[A-Za-z0-9_-]{43}", state):
        respond("400 Bad Request", [("Cache-Control","no-store")])
        return [b"Invalid login state"]
    params = {"state":state}
    code = args.get("code", [""])[0]
    if code and len(code) <= 2048:
        params["code"] = code
    respond("302 Found", [("Cache-Control","no-store"),("Referrer-Policy","no-referrer"),
                         ("Location","rider-telegram-login://complete?"+urlencode(params)),("Content-Length","0")])
    return [b""]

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
    uri = TELEGRAM+"/.well-known/jwks.json" if provider=="telegram" else APPLE+"/auth/keys"
    return jwt.PyJWKSet.from_dict(provider_json(Request(uri))).keys


def subject(provider, raw, nonce, verifier):
    import jwt
    issuer = APPLE if provider=="apple" else TELEGRAM
    client = os.environ["RIDER_"+provider.upper()+"_CLIENT_ID"]
    if provider=="telegram":
        code = raw.get("code")
        if not isinstance(code,str) or not 0 < len(code) <= 2048:
            raise ValueError("code")
        payload = urlencode(dict(grant_type="authorization_code",code=code,code_verifier=verifier,
                                 client_id=client,redirect_uri=os.environ["RIDER_TELEGRAM_CALLBACK"])).encode()
        basic = base64.b64encode((client+":"+os.environ["RIDER_TELEGRAM_CLIENT_SECRET"]).encode()).decode()
        token = provider_json(Request(TELEGRAM+"/token", data=payload, headers={"Authorization":"Basic "+basic}))["id_token"]
    else:
        token = raw.get("token")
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
                            options={"require":["iss","sub","aud","iat","exp","nonce"]})
    except jwt.PyJWTError as error:
        raise ValueError("invalid identity") from error
    sub = claims["sub"]
    if not isinstance(sub,str) or not 0 < len(sub) <= 255 or not isinstance(claims["nonce"],str) or not hmac.compare_digest(claims["nonce"],nonce):
        raise ValueError("invalid identity claims")
    return sub

def handle(db, device, path, raw, ip):
    provider = raw.get("provider")
    if provider not in ("telegram","apple") or not available()[provider]:
        return "503 Service Unavailable", {"error":"provider unavailable"}
    db.executescript(SCHEMA)
    db.execute("BEGIN IMMEDIATE")
    def current_owner():
        row = db.execute("SELECT owner FROM login_devices WHERE device=?", (device,)).fetchone()
        return row[0] if row else device
    owner = current_owner()
    stamp = int(time.time())
    db.execute("DELETE FROM identity_challenges WHERE expires<=?",(stamp,))
    if path.endswith("/start"):
        intent = raw.get("intent")
        if intent not in ("signIn","register","link"):
            raise ValueError("intent")
        if intent=="link" and not db.execute("SELECT 1 FROM login_contacts JOIN profiles ON id=owner WHERE owner=?",(owner,)).fetchone():
            return "403 Forbidden", {"error":"existing sign-in required"}
        key = accounts.secret_key(db)
        if not accounts.spend(db,[("oidc:device:"+device,60,1,3600),("oidc:ip:"+accounts.sealed(key,ip),300,1,3600)],stamp):
            return "429 Too Many Requests", {"error":"try later"}
        state,nonce,verifier = (secrets.token_urlsafe(32) for _ in range(3))
        db.execute("INSERT OR REPLACE INTO identity_challenges VALUES(?,?,?,?,?,?,?,?)",
                   (device,provider,state,owner,intent,nonce,verifier,stamp+600))
        result = dict(state=state,nonce=nonce)
        if provider=="telegram":
            challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).rstrip(b"=").decode()
            result["url"] = TELEGRAM+"/auth?"+urlencode(dict(client_id=os.environ["RIDER_TELEGRAM_CLIENT_ID"],
                redirect_uri=os.environ["RIDER_TELEGRAM_CALLBACK"],response_type="code",scope="openid",state=state,
                nonce=nonce,code_challenge=challenge,code_challenge_method="S256"))
        return "200 OK",result
    row = db.execute("SELECT intent,nonce,verifier FROM identity_challenges WHERE device=? AND provider=? AND owner=? AND state=?",
                     (device,provider,owner,raw.get("state"))).fetchone()
    if not row:
        return "403 Forbidden",{"error":"start again"}
    intent,nonce,verifier = row
    db.execute("DELETE FROM identity_challenges WHERE device=? AND provider=?",(device,provider))
    db.commit()
    try:
        sub = subject(provider,raw,nonce,verifier)
    except (ValueError,KeyError,TypeError,URLError,OSError,EOFError):
        return "403 Forbidden",{"error":"identity could not be verified"}
    db.execute("BEGIN IMMEDIATE")
    if current_owner()!=owner:
        return "409 Conflict",{"error":"account changed"}
    key = accounts.secret_key(db)
    digest = accounts.sealed(key,provider+":"+sub)
    found = db.execute("SELECT owner FROM login_contacts WHERE kind=? AND digest=?",(provider,digest)).fetchone()
    if intent=="signIn":
        if not found:
            return "200 OK",{"step":"unlinked"}
        target = found[0]
        security = accounts.security_row(db,target)
        if security and security[5]:
            return "200 OK",{"step":"passwordRequired"}
        if not accounts.may_use_account(db,owner,target):
            return "409 Conflict",{"error":"sign out first"}
        accounts.bind_account(db,device,owner,target)
    else:
        existing = db.execute("SELECT kind,digest FROM login_contacts WHERE owner=?",(owner,)).fetchall()
        if intent=="register" and found:
            return "200 OK",{"step":"alreadyRegistered"}
        if (intent=="register" and existing) or (intent=="link" and not existing):
            return "409 Conflict",{"error":"account changed"}
        if (found and found[0]!=owner) or any(k==provider and v!=digest for k,v in existing):
            return "409 Conflict",{"error":"identity is already linked"}
        db.execute("INSERT OR IGNORE INTO login_contacts(owner,kind,digest) VALUES(?,?,?)",(owner,provider,digest))
    return "200 OK",{"step":"complete"}
