"""Admin authentication: password (constant-time compare), rate-limited login, DB-backed sessions, CSRF."""
from __future__ import annotations

import hashlib
import hmac
import secrets
import threading
import time

from .db import DB

SESSION_TTL = 12 * 3600
COOKIE = "ota_admin"


class RateLimiter:
    """Sliding window: at most `limit` events per `window` seconds per key."""

    def __init__(self, limit: int, window: float, clock=time.monotonic):
        self.limit, self.window, self.clock = limit, window, clock
        self.events: dict[str, list[float]] = {}
        self.lock = threading.Lock()

    def _prune(self, key: str) -> list[float]:
        t = self.clock()
        ev = [e for e in self.events.get(key, []) if t - e < self.window]
        self.events[key] = ev
        return ev

    def blocked(self, key: str) -> bool:
        with self.lock:
            return len(self._prune(key)) >= self.limit

    def hit(self, key: str) -> None:
        with self.lock:
            self._prune(key).append(self.clock())

    def reset(self, key: str) -> None:
        with self.lock:
            self.events.pop(key, None)


def check_password(given: str, expected: str) -> bool:
    return hmac.compare_digest(hashlib.sha256(given.encode()).digest(), hashlib.sha256(expected.encode()).digest())


def _h(token: str) -> str:
    return hashlib.sha256(token.encode()).hexdigest()


def new_session(db: DB) -> str:
    token = secrets.token_urlsafe(32)
    db.x("DELETE FROM sessions WHERE expires_at<?", (time.time(),))
    db.x("INSERT INTO sessions(token_hash,expires_at) VALUES(?,?)", (_h(token), time.time() + SESSION_TTL))
    return token


def valid_session(db: DB, token: str | None) -> bool:
    if not token:
        return False
    r = db.one("SELECT expires_at FROM sessions WHERE token_hash=?", (_h(token),))
    return bool(r and r["expires_at"] > time.time())


def end_session(db: DB, token: str | None) -> None:
    if token:
        db.x("DELETE FROM sessions WHERE token_hash=?", (_h(token),))


def csrf_token(secret: bytes, session: str) -> str:
    return hmac.new(secret, b"csrf:" + session.encode(), hashlib.sha256).hexdigest()


def check_csrf(secret: bytes, session: str | None, given: str | None) -> bool:
    return bool(session and given and hmac.compare_digest(csrf_token(secret, session), given))
