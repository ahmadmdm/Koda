"""SQLite storage. One connection, serialized with a lock (traffic is tiny)."""
from __future__ import annotations

import json
import sqlite3
import threading
import time
from pathlib import Path

ENROLL_TTL = 24 * 3600  # how long a new request's enrolment link (.mobileconfig) works

SCHEMA = """
CREATE TABLE IF NOT EXISTS requests (
    id TEXT PRIMARY KEY,              -- secret status token in the friend's URL
    enroll_token TEXT UNIQUE NOT NULL,-- one-time token in the .mobileconfig URL
    enroll_used INTEGER NOT NULL DEFAULT 0,
    created_at REAL NOT NULL,
    updated_at REAL NOT NULL,
    note TEXT,                        -- name the friend typed (optional)
    invite_code TEXT,
    udid TEXT,                        -- canonical (upper case), see udid.py
    product TEXT,
    os_version TEXT,
    device_name TEXT,
    status TEXT NOT NULL,             -- awaiting_profile | pending | approved | rejected | failed
    error TEXT,
    ip TEXT
);
CREATE INDEX IF NOT EXISTS requests_udid ON requests(udid);
CREATE TABLE IF NOT EXISTS devices (
    udid TEXT PRIMARY KEY,
    name TEXT,
    product TEXT,
    asc_id TEXT,                      -- App Store Connect device resource id, once registered
    state TEXT NOT NULL,              -- approved | registered | error | removed
    error TEXT,
    created_at REAL NOT NULL,
    updated_at REAL NOT NULL
);
CREATE TABLE IF NOT EXISTS invites (
    code TEXT PRIMARY KEY,
    label TEXT,
    max_uses INTEGER NOT NULL,
    uses INTEGER NOT NULL DEFAULT 0,
    expires_at REAL,
    revoked INTEGER NOT NULL DEFAULT 0,
    created_at REAL NOT NULL
);
CREATE TABLE IF NOT EXISTS sessions (
    token_hash TEXT PRIMARY KEY,
    expires_at REAL NOT NULL
);
CREATE TABLE IF NOT EXISTS kv (
    k TEXT PRIMARY KEY,
    v TEXT NOT NULL
);
"""


class DB:
    def __init__(self, path: Path | str):
        self.path = str(path)
        self.lock = threading.RLock()
        self.conn = sqlite3.connect(self.path, check_same_thread=False, isolation_level=None)
        self.conn.row_factory = sqlite3.Row
        with self.lock:
            self.conn.execute("PRAGMA journal_mode=WAL")
            self.conn.executescript(SCHEMA)

    def q(self, sql: str, args: tuple = ()) -> list[sqlite3.Row]:
        with self.lock:
            return self.conn.execute(sql, args).fetchall()

    def one(self, sql: str, args: tuple = ()) -> sqlite3.Row | None:
        rows = self.q(sql, args)
        return rows[0] if rows else None

    def x(self, sql: str, args: tuple = ()) -> int:
        with self.lock:
            return self.conn.execute(sql, args).rowcount

    def tx(self):
        """`with db.tx():` -> BEGIN IMMEDIATE ... COMMIT (holds the lock)."""
        db = self

        class _Tx:
            def __enter__(self):
                db.lock.acquire()
                db.conn.execute("BEGIN IMMEDIATE")
                return db

            def __exit__(self, et, ev, tb):
                try:
                    db.conn.execute("ROLLBACK" if et else "COMMIT")
                finally:
                    db.lock.release()
                return False

        return _Tx()

    # key/value JSON state (current build, last job, cached device counts, ...)
    def get(self, k: str, default=None):
        r = self.one("SELECT v FROM kv WHERE k=?", (k,))
        return json.loads(r["v"]) if r else default

    def put(self, k: str, v) -> None:
        self.x("INSERT INTO kv(k,v) VALUES(?,?) ON CONFLICT(k) DO UPDATE SET v=excluded.v", (k, json.dumps(v)))


def now() -> float:
    return time.time()
