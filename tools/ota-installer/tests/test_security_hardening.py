"""Hardening of the public server: body-size caps, auth before parsing, parser robustness, rate-limit
buckets, the in-container CLI vs. the global lockout, client text in Telegram/admin, device-sync races."""
import io
import os
import plistlib
import re
import tempfile
import zipfile

import pytest
from fastapi.testclient import TestClient

from conftest import ADMIN_PW
from ota import auth, cms, mobileconfig, notify, web
from test_latest_maintenance import StubASC, env  # noqa: F401
from test_web_flow import client, device_body, login, signed_calls, start_request, tiny_ipa  # noqa: F401


@pytest.fixture
def spooled(monkeypatch):
    """Every SpooledTemporaryFile the multipart parser creates (i.e. bytes written to /tmp)."""
    import starlette.formparsers as fp
    made = []

    class Spy(tempfile.SpooledTemporaryFile):
        def __init__(self, *a, **k):
            super().__init__(*a, **k)
            made.append(self)
    monkeypatch.setattr(fp, "SpooledTemporaryFile", Spy)
    return made


def _counting(total_mb: int, counter: list):
    def gen():
        for _ in range(total_mb):
            counter.append(1)
            yield b"x" * (1 << 20)
    return gen()


# --- body sizes ------------------------------------------------------------------------------------
def test_enroll_with_unknown_token_never_reads_the_body(client):
    read = []
    r = client.post("/enroll?token=not-a-real-token", content=_counting(40, read))
    assert r.status_code == 403
    assert len(read) <= 1  # used to buffer all 40 MB in memory first


def test_enroll_body_is_capped_and_the_token_survives(client):
    rid, token = start_request(client)
    r = client.post(f"/enroll?token={token}", content=b"\x30" * (web.MAX_ENROLL_BODY + 1))
    assert r.status_code == 413
    # nothing consumed: the real device answer still works
    r = client.post(f"/enroll?token={token}", content=device_body("00008140-0000000000000F01", token),
                    follow_redirects=False)
    assert r.status_code == 301


@pytest.mark.parametrize("path", ["/request", "/admin/login", "/admin/invites", "/admin/requests/x/approve"])
def test_form_endpoints_reject_big_bodies_before_parsing(client, spooled, path):
    r = client.post(path, files={"junk": ("a.bin", b"A" * (2 << 20))}, data={"name": "x"})
    assert r.status_code == 413
    assert spooled == []  # the multipart parser never started


def test_anonymous_admin_upload_is_refused_before_the_body_is_parsed(client, spooled):
    r = client.post("/admin/upload", files={"file": ("a.ipa", b"A" * (3 << 20))}, data={"csrf": "x"})
    assert r.status_code == 401
    assert spooled == []  # used to spool the whole file to /tmp (tmpfs) before the auth check
    assert client.app_ref.state.db.get("base_ipa") is None


def test_admin_upload_from_the_browser_still_works(client):
    csrf = login(client)
    files = {"file": ("A.ipa", tiny_ipa(), "application/octet-stream")}
    assert client.post("/admin/upload", files=files, data={"csrf": "wrong"}).status_code == 403
    r = client.post("/admin/upload", files=files, data={"csrf": csrf, "notes": "ملاحظة"}, follow_redirects=False)
    assert r.status_code == 303 and "err=" not in r.headers["location"], r.headers["location"]
    client.app_ref.state.pipeline.wait()
    meta = client.app_ref.state.db.get("base_ipa")
    assert meta["version"] == "5.4" and meta["notes"] == "ملاحظة"
    r = client.post("/admin/upload", data={"csrf": csrf}, follow_redirects=False)  # no file part
    assert r.status_code == 303 and "err=" in r.headers["location"]


def test_api_upload_still_streams_large_bodies(client):
    buf = io.BytesIO(tiny_ipa())
    with zipfile.ZipFile(buf, "a") as z:
        z.writestr("Payload/Koda.app/blob.bin", os.urandom(300 * 1024), compress_type=zipfile.ZIP_STORED)
    assert len(buf.getvalue()) > 4 * web.MAX_FORM_BODY
    r = client.post("/admin/api/upload", content=buf.getvalue(), headers={"Authorization": f"Bearer {ADMIN_PW}"})
    assert r.status_code == 200, r.text
    client.app_ref.state.pipeline.wait()


# --- device answer parsing -------------------------------------------------------------------------
@pytest.mark.parametrize("blob", [
    b"\x30\x80\x30\x80",                                   # indefinite length, no end-of-contents
    b"\x30\x80" * 3000,                                    # absurd nesting (was RecursionError)
    b"\x24\x80" * 40 + b"\x00\x00" * 40,
    b"\x30\x0d\x06\x09" + cms.OID_SIGNED_DATA + b"\xa0\x00",  # SignedData with an empty [0]
    b"\x30\x11\x06\x09" + cms.OID_SIGNED_DATA + b"\xa0\x04\x30\x02\x02\x00",  # truncated SignedData
])
def test_malformed_cms_raises_cms_error(blob):
    with pytest.raises(cms.CMSError):
        cms.signed_content(blob)
    with pytest.raises(ValueError):
        mobileconfig.parse_device_response(blob)


def test_device_answer_must_be_a_dictionary():
    for pl in ([1, 2], "x", 5):
        with pytest.raises(ValueError):
            mobileconfig.parse_device_response(plistlib.dumps(pl))


def test_malformed_enroll_body_is_400_not_500(client):
    rid, token = start_request(client)
    for body in (b"\x30\x80" * 3000, plistlib.dumps(["UDID"]), b"\x30\x80\x30\x80"):
        assert client.post(f"/enroll?token={token}", content=body).status_code == 400


def test_one_line_strips_line_breaks_and_bidi_controls():
    assert mobileconfig.one_line("iPhone\n\nتمت الموافقة https://evil.example x", 100) == \
        "iPhone تمت الموافقة https://evil.example x"
    assert mobileconfig.one_line("‮enohPi‬ \t Sara\r", 100) == "enohPi Sara"
    assert mobileconfig.one_line("آيفون سارة", 100) == "آيفون سارة"
    assert mobileconfig.one_line("x" * 300, 100) == "x" * 100


def test_client_text_reaches_telegram_and_admin_as_one_line(client, monkeypatch):
    sent = []
    monkeypatch.setattr(notify, "telegram", lambda s, text: sent.append(text))
    r = client.post("/request", data={"name": "Ali\nhttps://evil.example/admin"}, follow_redirects=False)
    rid = r.headers["location"].rsplit("/", 1)[1]
    token = plistlib.loads(client.get(f"/r/{rid}/enroll.mobileconfig").content)["PayloadContent"]["Challenge"]
    client.post(f"/enroll?token={token}",
                content=device_body("00008140-0000000000000F02", token, name="iPhone‮\nموافَق عليه"))
    assert len(sent) == 1
    first, second = sent[0].split("\n")  # only the server's own line break, before the /admin link
    assert "iPhone موافَق عليه" in first and "Ali https://evil.example/admin" in first
    assert second == "https://ota.example.test/admin"
    row = client.app_ref.state.db.one("SELECT device_name, note FROM requests WHERE id=?", (rid,))
    assert row["device_name"] == "iPhone موافَق عليه" and row["note"] == "Ali https://evil.example/admin"


# --- rate limiting ---------------------------------------------------------------------------------
def test_rate_limiter_forgets_idle_keys():
    t = [0.0]
    rl = auth.RateLimiter(3, 60, clock=lambda: t[0])
    for i in range(10_000):
        assert not rl.blocked(f"10.0.{i // 256}.{i % 256}")
    assert rl.events == {}  # every address that was only checked used to stay forever
    for i in range(auth.RateLimiter.SWEEP_AT - 1):
        rl.hit(f"k{i}")
    t[0] = 61
    rl.hit("fresh")  # reaching the threshold sweeps the expired keys
    assert list(rl.events) == ["fresh"]
    for _ in range(3):
        rl.hit("ip")
    assert rl.blocked("ip")  # limiting itself is unchanged
    t[0] = 200
    assert not rl.blocked("ip") and "ip" not in rl.events


def test_ipv6_clients_share_their_64_bucket(settings, signed_calls):
    settings.trust_cf_ip = True
    c = TestClient(web.create_app(settings), base_url="https://ota.example.test")
    for i in range(10):
        r = c.post("/request", data={"name": "x"}, headers={"CF-Connecting-IP": f"2001:db8:1:2::{i + 1:x}"},
                   follow_redirects=False)
        assert r.status_code == 303
    # a new address in the same /64 is the same subscriber
    r = c.post("/request", data={"name": "x"}, headers={"CF-Connecting-IP": "2001:db8:1:2:ffff::9"})
    assert r.status_code == 429
    r = c.post("/request", data={"name": "x"}, headers={"CF-Connecting-IP": "2001:db8:1:3::1"},
               follow_redirects=False)
    assert r.status_code == 303
    r = c.post("/request", data={"name": "x"}, headers={"CF-Connecting-IP": "198.51.100.7"}, follow_redirects=False)
    assert r.status_code == 303


def test_global_login_lockout_does_not_block_the_in_container_cli(settings, signed_calls):
    app = web.create_app(settings)
    for i in range(6):  # 6 networks x 5 wrong passwords = the global limit of 30
        outside = TestClient(app, base_url="https://ota.example.test", client=(f"203.0.113.{i}", 1000))
        for _ in range(5):
            assert outside.post("/admin/login", data={"password": "guess"}).status_code == 401
    outside = TestClient(app, base_url="https://ota.example.test", client=("203.0.113.99", 1000))
    assert outside.post("/admin/login", data={"password": ADMIN_PW}).status_code == 429  # still locked
    assert outside.get("/admin/api/status", headers={"Authorization": f"Bearer {ADMIN_PW}"}).status_code == 429

    cli = TestClient(app, base_url="http://127.0.0.1:8000", client=("127.0.0.1", 40000))
    assert cli.get("/admin/api/status", headers={"Authorization": f"Bearer {ADMIN_PW}"}).status_code == 200
    assert cli.get("/admin/api/status", headers={"Authorization": "Bearer wrong"}).status_code == 401
    assert cli.get("/admin/api/status").status_code == 401
    # loopback relayed by a proxy on the same host is internet traffic
    relayed = cli.get("/admin/api/status", headers={"Authorization": f"Bearer {ADMIN_PW}",
                                                    "X-Forwarded-For": "203.0.113.5"})
    assert relayed.status_code == 429


# --- maintenance device sync -----------------------------------------------------------------------
def test_sync_keeps_a_device_registered_while_the_list_was_fetched(env):  # noqa: F811
    mt, p, db, _ = env(StubASC(udids=["U1", "U2"]))
    db.x("INSERT INTO devices(udid,name,state,created_at,updated_at) VALUES('U1','x','registered',0,0)")
    db.x("INSERT INTO requests(id,enroll_token,created_at,updated_at,status,udid) "
         "VALUES('r3','t3',0,0,'approved','U3')")
    asc = mt.pipeline.asc_factory()
    original = asc.enabled_ios_devices

    def listing_while_a_job_registers_u3():
        devices = original()  # Apple's answer predates U3's registration...
        db.x("INSERT INTO devices(udid,name,state,created_at,updated_at) "
             "VALUES('U3','x','registered',strftime('%s','now')+1,strftime('%s','now')+1)")
        return devices
    asc.enabled_ios_devices = listing_while_a_job_registers_u3
    mt.run_once()
    assert db.one("SELECT state FROM devices WHERE udid='U3'")["state"] == "registered"
    assert db.one("SELECT status FROM requests WHERE id='r3'")["status"] == "approved"


def test_reenabled_device_gets_its_request_back(env):  # noqa: F811
    mt, p, db, _ = env(StubASC(udids=["U1"]))
    db.x("INSERT INTO devices(udid,name,state,created_at,updated_at) VALUES('U2','x','registered',0,0)")
    db.x("INSERT INTO devices(udid,name,state,created_at,updated_at) VALUES('U9','x','registered',0,0)")
    db.x("INSERT INTO requests(id,enroll_token,created_at,updated_at,status,udid) VALUES('r2','t2',0,0,'ready','U2')")
    db.x("INSERT INTO requests(id,enroll_token,created_at,updated_at,status,udid) VALUES('r9','t9',0,0,'ready','U9')")
    db.x("INSERT INTO requests(id,enroll_token,created_at,updated_at,status,udid,error) "
         "VALUES('own','t0',0,0,'rejected','U2',NULL)")  # rejected by the owner: stays rejected
    mt.run_once()
    assert {r["id"]: r["status"] for r in db.q("SELECT id, status FROM requests")} == \
        {"r2": "rejected", "r9": "rejected", "own": "rejected"}
    env(StubASC(udids=["U1", "U2", "U9"]))[0].run_once()
    status = {r["id"]: r["status"] for r in db.q("SELECT id, status FROM requests")}
    # U2 is still in the published build -> ready at once; U9 is not -> approved until the rebuild
    assert status == {"r2": "ready", "r9": "approved", "own": "rejected"}
    assert db.one("SELECT error FROM requests WHERE id='r2'")["error"] is None


def test_csrf_still_required_for_every_admin_form(client):
    csrf = login(client)
    for path in ("/admin/rebuild", "/admin/invites", "/admin/maintenance", "/admin/refresh-counts", "/admin/logout"):
        assert client.post(path, data={"csrf": "x" + csrf[1:]}).status_code == 403, path
    assert re.fullmatch(r"[0-9a-f]{64}", csrf)
