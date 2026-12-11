import time

import pytest

from ota import auth, invites
from ota.config import read_env_file, merged_env
from ota.db import DB


@pytest.fixture
def db(tmp_path):
    return DB(tmp_path / "t.sqlite3")


def test_single_use_code(db):
    code = invites.create(db, 1, "friend")
    assert len(code) == 8 and invites.is_valid(db, code.lower())
    assert invites.consume(db, code)
    assert not invites.consume(db, code)
    assert not invites.is_valid(db, code)


def test_n_use_code_and_revoke(db):
    code = invites.create(db, 3)
    assert invites.consume(db, code) and invites.consume(db, code)
    invites.revoke(db, code)
    assert not invites.consume(db, code)


def test_expired_and_unknown_codes(db):
    code = invites.create(db, 5, days_valid=1)
    db.x("UPDATE invites SET expires_at=? WHERE code=?", (time.time() - 1, code))
    assert not invites.consume(db, code)
    assert not invites.consume(db, "NOPE1234") and not invites.consume(db, "")
    with pytest.raises(ValueError):
        invites.create(db, 0)


def test_password_compare():
    assert auth.check_password("s3cret-pass", "s3cret-pass")
    assert not auth.check_password("s3cret-pasS", "s3cret-pass")
    assert not auth.check_password("", "s3cret-pass")


def test_rate_limiter():
    t = [0.0]
    rl = auth.RateLimiter(3, 60, clock=lambda: t[0])
    for _ in range(3):
        assert not rl.blocked("ip")
        rl.hit("ip")
    assert rl.blocked("ip") and not rl.blocked("other")
    t[0] = 61
    assert not rl.blocked("ip")


def test_sessions_and_csrf(db):
    tok = auth.new_session(db)
    assert auth.valid_session(db, tok) and not auth.valid_session(db, tok + "x")
    secret = b"k" * 32
    c = auth.csrf_token(secret, tok)
    assert auth.check_csrf(secret, tok, c) and not auth.check_csrf(secret, tok, "bad")
    auth.end_session(db, tok)
    assert not auth.valid_session(db, tok)


def test_env_file_format(tmp_path):
    f = tmp_path / "asc.env"
    f.write_text("ASC_KEY_ID=ABC123\nASC_ISSUER_ID=uuid-1\n# comment\nexport ASC_KEY_PATH='/x/AuthKey.p8'\n")
    assert read_env_file(f) == {"ASC_KEY_ID": "ABC123", "ASC_ISSUER_ID": "uuid-1", "ASC_KEY_PATH": "/x/AuthKey.p8"}
    env = merged_env({"OTA_ENV_FILES": str(f), "ASC_KEY_ID": "OVERRIDE"})
    assert env["ASC_KEY_ID"] == "OVERRIDE" and env["ASC_ISSUER_ID"] == "uuid-1"
