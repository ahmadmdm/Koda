"""Invite codes: a valid code auto-approves a request; each code has a number of uses."""
from __future__ import annotations

import secrets

from .db import DB, now

ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789"  # no 0/O/1/I


def normalize(code: str | None) -> str:
    return "".join(c for c in (code or "").upper() if c.isalnum())[:32]


def create(db: DB, max_uses: int = 1, label: str = "", days_valid: float | None = None, code: str | None = None) -> str:
    if max_uses < 1 or max_uses > 100:
        raise ValueError("max uses must be between 1 and 100")
    code = normalize(code) or "".join(secrets.choice(ALPHABET) for _ in range(8))
    expires = now() + days_valid * 86400 if days_valid else None
    db.x("INSERT INTO invites(code,label,max_uses,expires_at,created_at) VALUES(?,?,?,?,?)",
         (code, label[:80], max_uses, expires, now()))
    return code


def is_valid(db: DB, code: str | None) -> bool:
    code = normalize(code)
    if not code:
        return False
    r = db.one("SELECT * FROM invites WHERE code=?", (code,))
    return bool(r and not r["revoked"] and r["uses"] < r["max_uses"]
                and (r["expires_at"] is None or r["expires_at"] > now()))


def consume(db: DB, code: str | None) -> bool:
    """Atomically use one slot of the code. False if it is unknown, used up, expired or revoked."""
    code = normalize(code)
    if not code:
        return False
    return db.x("UPDATE invites SET uses=uses+1 WHERE code=? AND revoked=0 AND uses<max_uses "
                "AND (expires_at IS NULL OR expires_at>?)", (code, now())) == 1


def revoke(db: DB, code: str) -> None:
    db.x("UPDATE invites SET revoked=1 WHERE code=?", (normalize(code),))


def all(db: DB):
    return db.q("SELECT * FROM invites ORDER BY created_at DESC")
