"""Who may download a signed build: credentials carried in the URL.

iOS's installer fetches the itms-services manifest and then the IPA by itself, without cookies or custom
headers, so the credential has to travel in the query string of both URLs (the manifest repeats it in the IPA
URL). Three kinds:

* ``t=<request id>``  The friend's install page (/i/<request id>). Valid while that request is ready (device
                      enrolled, approved and in the published build); rejected/expired requests stop working.
* ``k=<app key>``     The app's own update check. A random server-wide key, generated once into
                      <data>/signing/app.key, is written into every re-signed build as Koda.app/OTAKey.txt
                      (before signing, so the signature seals it). The app sends it to /api/latest as X-OTA-Key
                      and gets links carrying it.
* ``g=<exp>.<mac>``   The transition for builds made before the key existed (<= 57): while the grace period
                      lasts, keyless /api/latest callers get links with HMAC(build, expiry). The period ends at
                      OTA_KEYLESS_UNTIL, else GRACE_DAYS after this version first started (recorded in the
                      DB), or when the owner ends it on /admin; tokens die with it.

Each credential opens only the current or the previous build. Anything else gets the same 404 as a missing
file; wrong credentials count against a per-network rate limiter. Credentials are compared in constant time
and never logged (`RedactSecrets` scrubs them from uvicorn's access log).
"""
from __future__ import annotations

import base64
import hashlib
import hmac
import logging
import os
import re
import secrets
import time
from pathlib import Path

from .db import DB, now

KEY_FILE = "app.key"             # in <data>/signing/ (mode 600), next to session.key
BUNDLE_KEY_FILE = "OTAKey.txt"   # in the signed Koda.app
GRACE_DAYS = 21
# Old apps keep the link from their last check (throttled to one per 6 hours) and open it without asking
# again, so a grace link must outlive that. Its lifetime adds no exposure: while the grace period lasts anyone
# can get a fresh one from /api/latest, and every grace link stops working the moment the period ends.
GRACE_TOKEN_TTL = 12 * 3600
MAX_CREDENTIAL = 256
STATS_DAYS = 14
_UA_BUILD = re.compile(r"^[^/\s]{1,80}/(\d{1,9}) CFNetwork/")  # URLSession's default User-Agent: App/57 CFNetwork/...


# --- the app key ------------------------------------------------------------------------------------
def load_or_create_key(path: Path) -> str:
    """The server-wide app key, created on first use (32 random bytes, URL-safe base64)."""
    try:
        key = path.read_text().strip()
    except FileNotFoundError:
        key = ""
    if len(key) >= 32:
        return key
    key = secrets.token_urlsafe(32)
    tmp = path.with_name(f".{path.name}.{secrets.token_hex(4)}.tmp")
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w") as f:
        f.write(key)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)
    return path.read_text().strip()


def same(given: str | None, expected: str | None) -> bool:
    """Constant-time equality of a credential from a URL or header with the expected one (never raises)."""
    if not given or not expected or len(given) > MAX_CREDENTIAL:
        return False
    return hmac.compare_digest(given.encode("utf-8", "replace"), expected.encode("utf-8", "replace"))


# --- grace tokens -----------------------------------------------------------------------------------
def _mac(secret: bytes, build_id: str, expires: int) -> str:
    d = hmac.new(secret, f"grace:{build_id}:{expires}".encode(), hashlib.sha256).digest()
    return base64.urlsafe_b64encode(d).rstrip(b"=").decode()


def grace_token(secret: bytes, build_id: str, expires: int) -> str:
    return f"{expires}.{_mac(secret, build_id, expires)}"


def grace_token_ok(secret: bytes, build_id: str, token: str | None, at: float) -> bool:
    """Signed by us for this build and not expired (the grace period itself is checked by `Grace`)."""
    if not token or len(token) > MAX_CREDENTIAL:
        return False
    exp_s, dot, mac = token.partition(".")
    if not dot or not exp_s.isascii() or not exp_s.isdigit() or len(exp_s) > 12:
        return False
    exp = int(exp_s)
    if not at < exp <= at + GRACE_TOKEN_TTL + 300:
        return False
    return same(mac, _mac(secret, build_id, exp))


class Grace:
    """The keyless grace period. DB kv "keyless_grace": {"since": first start of this version, "ended_at": ...}."""

    def __init__(self, db: DB, secret: bytes, configured_until: float | None = None):
        self.db, self.secret, self.configured_until = db, secret, configured_until
        state = db.get("keyless_grace") or {}
        if not state.get("since"):
            db.put("keyless_grace", {**state, "since": now()})

    def state(self) -> dict:
        return self.db.get("keyless_grace") or {}

    def until(self) -> float:
        st = self.state()
        end = (self.configured_until if self.configured_until is not None
               else float(st.get("since") or now()) + GRACE_DAYS * 86400)
        if st.get("ended_at"):
            end = min(end, float(st["ended_at"]))
        return end

    def active(self, at: float | None = None) -> bool:
        return (now() if at is None else at) < self.until()

    def end_now(self, at: float | None = None) -> None:
        with self.db.tx():
            self.db.put("keyless_grace", {**self.state(), "ended_at": now() if at is None else at})

    def token(self, build_id: str, at: float | None = None) -> str:
        return grace_token(self.secret, build_id, int(now() if at is None else at) + GRACE_TOKEN_TTL)

    def token_ok(self, token: str | None, build_id: str, at: float | None = None) -> bool:
        at = now() if at is None else at
        return self.active(at) and grace_token_ok(self.secret, build_id, token, at)


# --- keyless update checks, for /admin ----------------------------------------------------------------
def _day(at: float) -> str:
    return time.strftime("%Y-%m-%d", time.gmtime(at))


def record_keyless(db: DB, at: float, *, bad_key: bool = False, user_agent: str = "") -> None:
    """Count an update check without a valid key (per UTC day; the app build from URLSession's User-Agent)."""
    m = _UA_BUILD.match(user_agent or "")
    with db.tx():
        st = db.get("keyless_checks") or {}
        days = dict(st.get("days") or {})
        d = days.get(_day(at)) or {"n": 0, "bad_key": 0, "builds": {}}
        d["n"] += 1
        if bad_key:
            d["bad_key"] += 1
        if m and (m.group(1) in d["builds"] or len(d["builds"]) < 20):
            d["builds"][m.group(1)] = d["builds"].get(m.group(1), 0) + 1
        days[_day(at)] = d
        db.put("keyless_checks", {"days": dict(sorted(days.items())[-STATS_DAYS:]), "last": at})


def keyless_stats(db: DB, at: float, days: int = 7) -> dict:
    """Keyless checks during the last `days` UTC days (today included)."""
    st = db.get("keyless_checks") or {}
    first = _day(at - (days - 1) * 86400)
    n = bad = 0
    builds: dict[str, int] = {}
    for day, d in (st.get("days") or {}).items():
        if day >= first:
            n += d.get("n", 0)
            bad += d.get("bad_key", 0)
            for b, c in (d.get("builds") or {}).items():
                builds[b] = builds.get(b, 0) + c
    return {"n": n, "bad_key": bad, "builds": sorted(builds.items(), key=lambda x: int(x[0])),
            "last": st.get("last")}


# --- no credentials in logs -----------------------------------------------------------------------------
_SECRET_QUERY = re.compile(r"([?&](?:k|t|g|token)=)[^&#\s\"]+")
_SECRET_PATH = re.compile(r"(/(?:api/r|r|i|admin/requests)/)[^/?#\s\"]+")


def redact(text: str) -> str:
    """Request ids in paths and credentials in query strings -> ***."""
    return _SECRET_PATH.sub(r"\1***", _SECRET_QUERY.sub(r"\1***", text))


class RedactSecrets(logging.Filter):
    """uvicorn's access log prints every request line, query string included."""

    def filter(self, record: logging.LogRecord) -> bool:
        if isinstance(record.args, tuple):
            record.args = tuple(redact(a) if isinstance(a, str) else a for a in record.args)
        elif isinstance(record.msg, str) and not record.args:
            record.msg = redact(record.msg)
        return True


def install_log_redaction(logger_name: str = "uvicorn.access") -> None:
    lg = logging.getLogger(logger_name)
    if not any(isinstance(f, RedactSecrets) for f in lg.filters):
        lg.addFilter(RedactSecrets())
