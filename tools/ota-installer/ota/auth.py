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
    """Sliding window: at most `limit` events per `window` seconds per key.

    Keys without events inside the window are dropped, so the table only holds recently active clients
    (it used to keep an entry for every address that ever made a request, growing without bound).
    """

    SWEEP_AT = 4096  # sweep idle keys once the table is this big (then again at twice the live size)

    def __init__(self, limit: int, window: float, clock=time.monotonic):
        self.limit, self.window, self.clock = limit, window, clock
        self.events: dict[str, list[float]] = {}
        self.lock = threading.Lock()
        self._next_sweep = self.SWEEP_AT

    def _prune(self, key: str) -> list[float]:
        t = self.clock()
        ev = [e for e in self.events.get(key, ()) if t - e < self.window]
        if ev:
            self.events[key] = ev
        else:
            self.events.pop(key, None)
        return ev

    def _sweep(self) -> None:
        t = self.clock()
        for k in [k for k, ev in self.events.items() if not ev or t - ev[-1] >= self.window]:
            del self.events[k]
        self._next_sweep = max(self.SWEEP_AT, 2 * len(self.events))  # amortised O(1) per hit

    def blocked(self, key: str) -> bool:
        with self.lock:
            return len(self._prune(key)) >= self.limit

    def hit(self, key: str) -> None:
        with self.lock:
            ev = self._prune(key)
            ev.append(self.clock())
            self.events[key] = ev
            if len(self.events) >= self._next_sweep:
                self._sweep()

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
