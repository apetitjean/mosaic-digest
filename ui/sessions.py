"""Sign-in sessions of the interface: a cookie given by /login, checked by web.verify.

- The cookie holds a random token. The state database keeps only its hash, with the end of the session (kv
  "ui.sessions"), so signing out really ends it and a copy of the database opens nothing.
- A session belongs to the credentials it was opened with: a new user name or password, wherever it is set
  (Settings, manage.py, .env, Docker secret), ends it.
- "Stay signed in": REMEMBER_DAYS without a visit end the session. Otherwise the browser forgets the cookie when it
  closes, and SHORT_HOURS without a visit end it. Each visit starts that time again (written once in a while only).
"""
import hashlib
import hmac
import secrets
import time
from typing import Optional

import settings_store
import state_db
from core import state

COOKIE = "mosaic_session"
REMEMBER_DAYS = 30
SHORT_HOURS = 24
MAX_SESSIONS = 50
_KV = "ui.sessions"


def _hash(token: str) -> str:
    return hashlib.sha256(token.encode()).hexdigest()


def _bound(token: str) -> str:
    """Ties the session to the current credentials. Keyed by the token, which is stored nowhere: the database
    gives no way to try passwords."""
    return hmac.new(token.encode(), settings_store.credentials_id().encode(), hashlib.sha256).hexdigest()


def _lifetime(remember: bool) -> int:
    return REMEMBER_DAYS * 86400 if remember else SHORT_HOURS * 3600


def create(remember: bool, alone: bool = False) -> str:
    """New session, returns its token. alone: every other session ends."""
    token, now = secrets.token_urlsafe(32), time.time()

    def add(sessions):
        kept = {} if alone else {k: v for k, v in (sessions or {}).items() if v["expires"] > now}
        for k in sorted(kept, key=lambda k: kept[k]["expires"])[:max(0, len(kept) - MAX_SESSIONS + 1)]:
            del kept[k]
        kept[_hash(token)] = {"bound": _bound(token), "remember": remember, "expires": now + _lifetime(remember)}
        return kept

    with state() as conn:
        state_db.kv_update(conn, _KV, add)
    return token


def check(token: Optional[str]) -> Optional[dict]:
    """The session of a cookie: {"remember", "renewed"}, None when it is unknown, over, or of older credentials."""
    if not token or len(token) > 100:
        return None
    key, now = _hash(token), time.time()
    with state() as conn:
        found = (state_db.kv_get(conn, _KV) or {}).get(key)
        if not found or found["expires"] <= now or not hmac.compare_digest(found["bound"], _bound(token)):
            return None
        life = _lifetime(found["remember"])
        renew = found["expires"] - now < life * (1 - 1 / 24)   # 30 h for 30 days, 1 h for 24 hours
        if renew:
            def extend(sessions):
                if key in (sessions or {}):   # not signed out in the meantime
                    sessions[key]["expires"] = now + life
                return sessions or {}
            state_db.kv_update(conn, _KV, extend)
    return {"remember": found["remember"], "renewed": renew}


def end(token: Optional[str]) -> None:
    if token:
        with state() as conn:
            state_db.kv_update(conn, _KV, lambda s: {k: v for k, v in (s or {}).items() if k != _hash(token)})


def set_cookie(request, response, token: str, remember: bool) -> None:
    """Closed to scripts, never sent with a form of another site, HTTPS only when the page came by HTTPS."""
    https = request.url.scheme == "https" or request.headers.get("x-forwarded-proto", "").split(",")[0].strip().lower() == "https"
    response.set_cookie(COOKIE, token, max_age=_lifetime(True) if remember else None, httponly=True, samesite="lax", secure=https)
