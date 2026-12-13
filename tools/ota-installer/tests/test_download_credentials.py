"""Download credentials (access.py): per-request install links, the app key, the keyless grace period, rate limits,
no credentials in logs. Plus the other review fixes: canonical UDIDs, purge of never-enrolled requests, the
sealed OTAKey.txt, and the cap on Apple's Retry-After."""
import datetime as dt
import hashlib
import json
import logging
import plistlib
import re
import shutil
import stat
from urllib.parse import unquote

import httpx
import pytest
from fastapi.testclient import TestClient

from conftest import ADMIN_PW
from ota import access, mobileconfig, signer, udid as udids, web
from ota.asc import MAX_RETRY_AFTER, ASCClient
from ota.config import Settings, parse_until
from ota.db import DB, ENROLL_TTL, now
from ota.fake_apple import FakeASC
from test_asc import FakeAPI
from test_web_flow import client, device_body, login, signed_calls, start_request, upload  # noqa: F401

HOST = "https://ota.example.test"
UDID = "00008140-0000000000000C01"


# --- helpers -----------------------------------------------------------------------------------------
def ready_request(c, udid=UDID):
    """A request whose device is approved and in the published build -> (request id, current build)."""
    if c.app_ref.state.db.get("base_ipa") is None:
        upload(c)
    rid, token = start_request(c)
    c.post(f"/enroll?token={token}", content=device_body(udid, token))
    c.post(f"/admin/requests/{rid}/approve", data={"csrf": login(c)})
    c.app_ref.state.pipeline.wait()
    assert c.get(f"/api/r/{rid}").json()["status"] == "ready", c.app_ref.state.db.get("job")
    return rid, c.app_ref.state.db.get("current_build")


def rebuild(c):
    c.post("/admin/rebuild", data={"csrf": login(c)})
    c.app_ref.state.pipeline.wait()
    return c.app_ref.state.db.get("current_build")


def install_manifest_url(c, rid):
    m = re.search(r'href="(itms-services://[^"]+)"', c.get(f"/i/{rid}").text)
    return unquote(m.group(1).split("url=", 1)[1])


def ipa_url_in(c, manifest_url):
    r = c.get(manifest_url)
    assert r.status_code == 200, (manifest_url, r.status_code)
    return plistlib.loads(r.content)["items"][0]["assets"][0]["url"]


def ipa_bytes(c, build):
    return (c.app_ref.state.settings.data_dir / "builds" / build["id"] / "A.ipa").read_bytes()


def assert_downloads(c, build, manifest_url, param, value):
    """manifest -> IPA URL with the same credential -> whole file, a range, and HEAD."""
    ipa_url = ipa_url_in(c, manifest_url)
    assert ipa_url == f"{HOST}/b/{build['id']}/A.ipa?{param}={value}"
    data = ipa_bytes(c, build)
    full = c.get(ipa_url)
    assert full.status_code == 200 and full.content == data
    assert full.headers["cache-control"] == "no-store"
    part = c.get(ipa_url, headers={"Range": "bytes=5-14"})
    assert part.status_code == 206 and part.content == data[5:15]
    assert part.headers["content-range"] == f"bytes 5-14/{len(data)}"
    head = c.head(ipa_url)
    assert head.status_code == 200 and int(head.headers["content-length"]) == len(data)


def latest(c, key=None, **headers):
    if key is not None:
        headers["X-OTA-Key"] = key
    return c.get("/api/latest", headers=headers)


# --- per-request install links (t) -------------------------------------------------------------------
def test_install_link_carries_the_request_token_end_to_end(client):
    rid, build = ready_request(client)
    url = install_manifest_url(client, rid)
    assert url == f"{HOST}/b/{build['id']}/manifest.plist?t={rid}"
    man = client.get(url)
    assert man.headers["cache-control"] == "no-store"
    item = plistlib.loads(man.content)["items"][0]
    assert item["metadata"]["bundle-identifier"] == "com.koda.ios.t45n44"
    assert_downloads(client, build, url, "t", rid)


@pytest.mark.parametrize("query", ["", "?t=", "?t=not-a-request", "?k=wrong", "?g=wrong", "?x=1",
                                   "?t=%C3%BC", "?k=" + "a" * 300])
def test_without_a_valid_credential_it_is_the_404_of_a_missing_file(client, query):
    ready_request(client)
    bid = client.app_ref.state.db.get("current_build")["id"]
    missing = client.get("/b/no-such-build/A.ipa")
    for path in (f"/b/{bid}/manifest.plist", f"/b/{bid}/A.ipa"):
        r = client.get(path + query)
        assert (r.status_code, r.content) == (404, missing.content)  # not 401: nothing to learn
        assert client.head(path + query).status_code == 404


def test_request_token_works_only_while_the_request_is_ready(client):
    rid, build = ready_request(client)
    url = f"/b/{build['id']}/manifest.plist?t={rid}"
    assert client.get(url).status_code == 200
    # a request still waiting for approval, and one still waiting for its profile
    pending, token = start_request(client)
    client.post(f"/enroll?token={token}", content=device_body("00008140-0000000000000C02", token))
    assert client.get(f"/api/r/{pending}").json()["status"] == "pending"
    fresh, _ = start_request(client)
    for other in (pending, fresh):
        assert client.get(f"/b/{build['id']}/manifest.plist?t={other}").status_code == 404
        assert client.get(f"/b/{build['id']}/A.ipa?t={other}").status_code == 404
    # the device dropped out of the published build (e.g. disabled at Apple, rebuild pending)
    db = client.app_ref.state.db
    db.put("current_build", {**build, "udids": []})
    assert client.get(url).status_code == 404
    db.put("current_build", build)
    assert client.get(url).status_code == 200
    # the owner disables the device in App Store Connect: maintenance rejects the request, the link dies with it
    other, _ = ready_request(client, udid="00008140-0000000000000C03")  # (an empty device list is never trusted)
    fake = client.app_ref.state.settings.data_dir / "fake_apple" / "state.json"
    state = json.loads(fake.read_text())
    for d in state["devices"]:
        if d["attributes"]["udid"] == UDID:
            d["attributes"]["status"] = "DISABLED"
    fake.write_text(json.dumps(state))
    client.app_ref.state.maintenance.run_once()
    client.app_ref.state.pipeline.wait()  # the sync asked for a rebuild without the device
    assert client.get(f"/api/r/{rid}").json()["status"] == "rejected"
    build = client.app_ref.state.db.get("current_build")
    assert client.get(f"/b/{build['id']}/manifest.plist?t={rid}").status_code == 404
    assert client.get(f"/b/{build['id']}/A.ipa?t={rid}").status_code == 404
    assert client.get(f"/b/{build['id']}/A.ipa?t={other}").status_code == 200


def test_previous_build_still_downloads_older_ones_do_not(client):
    rid, first = ready_request(client)
    key = client.app_ref.state.settings.app_key()
    grace_url = latest(client).json()["manifest_url"]  # keyless, during the grace period
    g = grace_url.split("?g=", 1)[1]
    creds = {"t": rid, "k": key, "g": g}

    second = rebuild(client)
    assert second["id"] != first["id"]
    assert client.app_ref.state.db.get("previous_build")["id"] == first["id"]
    for p, v in creds.items():  # an install that started on the old build can still finish
        assert_downloads(client, first, f"{HOST}/b/{first['id']}/manifest.plist?{p}={v}", p, v)

    rebuild(client)
    for p, v in creds.items():
        assert client.get(f"/b/{first['id']}/manifest.plist?{p}={v}").status_code == 404
    # even with its folder back, a build older than the previous one is never offered
    builds = client.app_ref.state.settings.data_dir / "builds"
    shutil.copytree(builds / second["id"], builds / first["id"])
    for p, v in creds.items():
        assert client.get(f"/b/{first['id']}/A.ipa?{p}={v}").status_code == 404


# --- the app key (k) ---------------------------------------------------------------------------------
def test_app_key_is_generated_once_kept_private_and_stable(settings, signed_calls):
    app = web.create_app(settings)
    f = settings.data_dir / "signing" / access.KEY_FILE
    key = settings.app_key()
    assert f.read_text() == key and len(key) >= 43 and re.fullmatch(r"[A-Za-z0-9_-]+", key)
    assert stat.S_IMODE(f.stat().st_mode) == 0o600
    assert key not in repr(settings)
    again = Settings.from_env({"OTA_DATA_DIR": str(settings.data_dir), "OTA_PUBLIC_HOST": "ota.example.test",
                               "ADMIN_PASSWORD": ADMIN_PW, "OTA_FAKE_APPLE": "1"})
    web.create_app(again)
    assert again.app_key() == key
    assert app.state.settings.app_key() == key


def test_update_check_with_the_app_key_gets_links_that_carry_it(client):
    _, build = ready_request(client)
    key = client.app_ref.state.settings.app_key()
    r = latest(client, f"  {key} ")
    j = r.json()
    assert j["manifest_url"] == f"{HOST}/b/{build['id']}/manifest.plist?k={key}"
    assert_downloads(client, build, j["manifest_url"], "k", key)
    assert access.keyless_stats(client.app_ref.state.db, now())["n"] == 0  # a keyed check is not "keyless"
    login(client)
    page = client.get("/admin").text
    assert key not in page and "تحمل المفتاح" in page
    assert key not in client.get("/admin/api/status", headers={"Authorization": f"Bearer {ADMIN_PW}"}).text


def test_same_is_constant_time_and_total():
    key = "A" * 43
    assert access.same(key, key)
    for given in (None, "", "A" * 42, "B" * 43, "Ü" * 43, "\udcff" * 43, "A" * 300):
        assert not access.same(given, key)
    assert not access.same(key, "")


# --- the keyless grace period (g) ------------------------------------------------------------------
def test_keyless_check_during_the_grace_period_gets_a_short_lived_link(client):
    _, build = ready_request(client)
    j = latest(client, **{"User-Agent": "A%21/57 CFNetwork/3826.400.120 Darwin/25.0.0"}).json()
    url = j["manifest_url"]
    assert url.startswith(f"{HOST}/b/{build['id']}/manifest.plist?g=")
    g = url.split("?g=", 1)[1]
    exp = int(g.split(".")[0])
    assert abs(exp - (now() + access.GRACE_TOKEN_TTL)) < 60
    assert_downloads(client, build, url, "g", g)
    # a wrong key is treated like no key (and counted as such)
    assert latest(client, "wrong-key").json()["manifest_url"].startswith(f"{HOST}/b/{build['id']}/manifest.plist?g=")
    st = access.keyless_stats(client.app_ref.state.db, now())
    assert (st["n"], st["bad_key"], st["builds"]) == (2, 1, [("57", 1)])
    page = client.get("/admin").text
    assert "فحوص تحديث بلا مفتاح" in page and "57×1" in page and "مفعّلة" in page
    assert "إنهاء فترة السماح الآن" in page


@pytest.mark.parametrize("until", ["2020-01-01", "2026-12-01T10:00:00Z"])
def test_after_the_grace_period_keyless_checks_get_no_links(settings, signed_calls, until):
    settings.keyless_until = parse_until(until)
    c = TestClient(web.create_app(settings), base_url=HOST)
    c.app_ref = c.app
    rid, build = ready_request(c)
    for r in (latest(c), latest(c, "wrong-key")):
        assert r.status_code == 200 and list(r.json()) == ["version", "build", "published_at", "notes"]
        assert "/b/" not in r.text
    # a token signed by this server is worthless once the period is over
    g = access.grace_token(settings.session_secret(), build["id"], int(now()) + 3600)
    assert c.get(f"/b/{build['id']}/manifest.plist?g={g}").status_code == 404
    # the app key and the install links are unaffected
    key = settings.app_key()
    assert latest(c, key).json()["manifest_url"].endswith(f"?k={key}")
    assert c.get(f"/b/{build['id']}/A.ipa?t={rid}").status_code == 200
    assert "انتهت" in c.get("/admin").text and "OTA_KEYLESS_UNTIL" in c.get("/admin").text


def test_grace_period_defaults_to_21_days_after_this_version_first_started(settings, signed_calls):
    t0 = now()
    app = web.create_app(settings)
    since = app.state.db.get("keyless_grace")["since"]
    assert t0 - 1 <= since <= now()
    assert app.state.grace.until() == pytest.approx(since + 21 * 86400)
    assert app.state.grace.active()
    # recorded once: a restart does not move it
    app.state.db.put("keyless_grace", {"since": since - 22 * 86400})
    app2 = web.create_app(settings)
    assert app2.state.db.get("keyless_grace")["since"] == since - 22 * 86400
    assert not app2.state.grace.active()
    # OTA_KEYLESS_UNTIL decides when set
    s3 = Settings.from_env({"OTA_DATA_DIR": str(settings.data_dir), "OTA_PUBLIC_HOST": "ota.example.test",
                            "ADMIN_PASSWORD": ADMIN_PW, "OTA_FAKE_APPLE": "1", "OTA_KEYLESS_UNTIL": "2099-01-05"})
    app3 = web.create_app(s3)
    assert app3.state.grace.until() == dt.datetime(2099, 1, 5, tzinfo=dt.timezone.utc).timestamp()
    assert app3.state.grace.active()


def test_keyless_until_parsing():
    assert parse_until("") is None and parse_until(None) is None and parse_until("  ") is None
    assert parse_until("2027-01-05") == dt.datetime(2027, 1, 5, tzinfo=dt.timezone.utc)
    assert parse_until("2027-01-05T18:00:00Z") == dt.datetime(2027, 1, 5, 18, tzinfo=dt.timezone.utc)
    assert parse_until("2027-01-05T18:00:00+03:00").hour == 18
    for bad in ("soon", "05/01/2027", "2027-13-01"):
        with pytest.raises(SystemExit):
            parse_until(bad)


def test_admin_can_end_the_grace_period_now(client):
    rid, build = ready_request(client)
    g_url = latest(client).json()["manifest_url"]
    assert client.get(g_url).status_code == 200
    csrf = login(client)
    assert client.post("/admin/keyless/end", data={"csrf": "x" + csrf[1:], "confirm": "1"}).status_code == 403
    r = client.post("/admin/keyless/end", data={"csrf": csrf}, follow_redirects=False)  # not confirmed
    assert r.status_code == 303 and "err=" in r.headers["location"]
    assert client.app_ref.state.grace.active()
    r = client.post("/admin/keyless/end", data={"csrf": csrf, "confirm": "1"}, follow_redirects=False)
    assert r.status_code == 303 and "msg=" in r.headers["location"]
    assert not client.app_ref.state.grace.active()
    assert client.get(g_url).status_code == 404  # links handed out before die at once
    assert "manifest_url" not in latest(client).json()
    page = client.get("/admin").text
    assert "أنهيتها يدويًا" in page and "إنهاء فترة السماح الآن" not in page
    assert client.get(f"/b/{build['id']}/manifest.plist?t={rid}").status_code == 200


def test_grace_tokens_are_bound_to_their_build_and_expiry(client):
    _, build = ready_request(client)
    secret, bid, t = client.app_ref.state.settings.session_secret(), build["id"], int(now())
    ok = access.grace_token(secret, bid, t + 600)
    assert client.get(f"/b/{bid}/manifest.plist?g={ok}").status_code == 200
    exp_s, mac = ok.split(".")
    bad = [access.grace_token(secret, bid, t - 5),                       # expired
           access.grace_token(secret, bid, t + 30 * 86400),              # far beyond any token we hand out
           access.grace_token(secret, "another-build", t + 600),         # another build
           access.grace_token(b"x" * 32, bid, t + 600),                  # not our secret
           f"{int(exp_s) + 1}.{mac}",                                    # expiry moved
           f"{exp_s}.{mac[:-1]}{'A' if mac[-1] != 'A' else 'B'}",        # signature changed
           "abc", "123", ".", f"{exp_s}.", "١٢٣٤٥٦٧٨٩٠.x", "1.2.3", "x" * 300]
    for token in bad:
        assert not access.grace_token_ok(secret, bid, token, now()), token
        assert client.get(f"/b/{bid}/A.ipa", params={"g": token}).status_code == 404, token


# --- rate limiting ---------------------------------------------------------------------------------
def test_wrong_credentials_are_rate_limited_per_network(settings, signed_calls):
    settings.trust_cf_ip = True
    c = TestClient(web.create_app(settings), base_url=HOST)
    c.app_ref = c.app
    rid, build = ready_request(c)
    key = settings.app_key()
    ipa = f"/b/{build['id']}/A.ipa"

    def net(ip):
        return {"CF-Connecting-IP": ip}
    for i in range(20):
        assert c.get(f"{ipa}?t=guess{i}", headers=net("203.0.113.5")).status_code == 404
    # this network is cut off, even with a valid credential...
    assert c.get(f"{ipa}?t={rid}", headers=net("203.0.113.5")).status_code == 429
    assert latest(c, key, **net("203.0.113.5")).status_code == 429
    # ...others are not
    assert c.get(f"{ipa}?t={rid}", headers=net("198.51.100.7")).status_code == 200
    # requests that carry no credential at all are not guesses
    for _ in range(30):
        assert c.get(ipa, headers=net("192.0.2.9")).status_code == 404
    assert c.get(f"{ipa}?k={key}", headers=net("192.0.2.9")).status_code == 200
    # wrong app keys on the update check count too
    for _ in range(20):
        assert latest(c, "wrong", **net("192.0.2.77")).status_code == 200
    assert latest(c, "wrong", **net("192.0.2.77")).status_code == 429
    assert latest(c, **net("192.0.2.77")).status_code == 200  # no key presented: nothing to guess


# --- no credentials in logs ------------------------------------------------------------------------
def test_credentials_never_reach_the_server_logs(client, caplog):
    caplog.set_level(logging.DEBUG)
    rid, build = ready_request(client)
    key = client.app_ref.state.settings.app_key()
    ipa_url_in(client, install_manifest_url(client, rid))
    ipa_url_in(client, latest(client, key).json()["manifest_url"])
    g_url = latest(client).json()["manifest_url"]
    ipa_url_in(client, g_url)
    g = g_url.split("?g=", 1)[1]
    server = [r for r in caplog.records if r.name.startswith(("ota", "uvicorn"))]
    assert server  # the job logged its progress
    for r in server:
        text = r.getMessage()
        assert key not in text and rid not in text and g not in text
    # uvicorn's access log (the request line, query string included) goes through the redaction filter
    access_log = logging.getLogger("uvicorn.access")
    assert any(isinstance(f, access.RedactSecrets) for f in access_log.filters)
    seen = []

    class Keep(logging.Handler):
        def emit(self, record):
            seen.append(self.format(record))
    h = Keep()
    access_log.addHandler(h)
    old_level = access_log.level
    access_log.setLevel(logging.INFO)
    try:
        for path in (f"/b/{build['id']}/A.ipa?k={key}", f"/b/{build['id']}/manifest.plist?t={rid}",
                     f"/i/{rid}", f"/r/{rid}", f"/api/r/{rid}", f"/enroll?token={key}", g_url,
                     f"/admin/requests/{rid}/approve"):
            access_log.info('%s - "%s %s HTTP/%s" %d', "198.51.100.7:5000", "GET", path, "1.1", 200)
    finally:
        access_log.removeHandler(h)
        access_log.setLevel(old_level)
    assert len(seen) == 8
    assert all(key not in line and rid not in line and g not in line for line in seen), seen
    assert f"/b/{build['id']}/A.ipa?k=***" in seen[0] and "/i/***" in seen[2]


def test_redact():
    assert access.redact("GET /b/abc/A.ipa?k=SECRET&x=1") == "GET /b/abc/A.ipa?k=***&x=1"
    assert access.redact("/b/abc/manifest.plist?t=RID") == "/b/abc/manifest.plist?t=***"
    assert access.redact("/enroll?token=TOK") == "/enroll?token=***"
    assert access.redact("/r/RID /i/RID/ /api/r/RID") == "/r/*** /i/***/ /api/r/***"
    assert access.redact("/static/style.css?v=1 /admin") == "/static/style.css?v=1 /admin"


# --- the key file inside the build ------------------------------------------------------------------
def _seal(bundle):
    """What a signer does with resources: hash every file of the bundle (nested bundles excluded)."""
    files2 = {}
    for p in sorted(bundle.rglob("*")):
        rel = p.relative_to(bundle).as_posix()
        if p.is_file() and not rel.startswith(("_CodeSignature/", "PlugIns/")) and rel != "Info.plist":
            files2[rel] = {"hash2": hashlib.sha256(p.read_bytes()).digest()}
    (bundle / "_CodeSignature").mkdir(exist_ok=True)
    (bundle / "_CodeSignature" / "CodeResources").write_bytes(plistlib.dumps({"files2": files2}))


def test_key_file_is_written_before_signing_and_must_be_sealed(client, monkeypatch):
    _, good = ready_request(client)
    checked = []

    def verify(bundle, ents, profile, sealed=None):
        checked.append((bundle.name, sorted(sealed or {})))
        return signer.sealed_problems(bundle, sealed) if sealed else []
    monkeypatch.setattr(signer, "verify_bundle", verify)
    # a signer that seals what it finds: the key file is there when it runs, so the build goes out
    original_sign = signer.sign_bundles

    def sign_and_seal(bundles, *a, **k):
        original_sign(bundles, *a, **k)  # the fixture's stub
        for b in bundles:
            _seal(b.path)
    monkeypatch.setattr(signer, "sign_bundles", sign_and_seal)
    new = rebuild(client)
    assert new["id"] != good["id"], client.app_ref.state.db.get("job")
    assert ("Koda.app", ["OTAKey.txt"]) in checked
    assert all(s == [] for name, s in checked if name != "Koda.app")  # extensions carry no key
    # a signer that leaves it out: the job fails and the last good build stays
    monkeypatch.setattr(signer, "sign_bundles", original_sign)
    assert rebuild(client) == new
    job = client.app_ref.state.db.get("job")
    assert job["state"] == "failed" and "OTAKey.txt is not sealed by the signature" in job["error"]
    assert client.app_ref.state.settings.app_key() not in str(job)


def test_sealed_problems(tmp_path):
    b = tmp_path / "Koda.app"
    b.mkdir()
    (b / "OTAKey.txt").write_text("k" * 43)
    assert signer.sealed_problems(b, {"OTAKey.txt": b"k" * 43}) == ["Koda.app: OTAKey.txt is not sealed by the signature"]
    _seal(b)
    assert signer.sealed_problems(b, {"OTAKey.txt": b"k" * 43}) == []
    assert signer.sealed_problems(b, {"OTAKey.txt": b"other"}) == ["Koda.app: OTAKey.txt is missing or changed"]
    (b / "OTAKey.txt").write_text("x" * 43)  # changed after signing
    assert signer.sealed_problems(b, {"OTAKey.txt": b"x" * 43}) == ["Koda.app: OTAKey.txt is not sealed by the signature"]


# --- never-enrolled requests are deleted -------------------------------------------------------------
def test_expired_never_enrolled_requests_are_deleted_with_their_tokens(client):
    db = client.app_ref.state.db
    old = now() - ENROLL_TTL - 2 * 3600
    rows = {  # id: (status, udid, enroll_used, created_at)
        "gone1": ("awaiting_profile", None, 0, old),
        "gone2": ("awaiting_profile", None, 1, old),           # interrupted mid-enrolment, no device
        "fresh": ("awaiting_profile", None, 0, now() - 3600),
        "edge": ("awaiting_profile", None, 0, now() - ENROLL_TTL - 1800),  # its link just died: kept a bit longer
        "pending": ("pending", "00008140-0000000000000D01", 1, old),
        "rejected": ("rejected", "00008140-0000000000000D02", 1, old),
    }
    for rid, (st, u, used, at) in rows.items():
        db.x("INSERT INTO requests(id,enroll_token,enroll_used,created_at,updated_at,status,udid) "
             "VALUES(?,?,?,?,?,?,?)", (rid, f"tok-{rid}", used, at, at, st, u))
    res = client.app_ref.state.maintenance.run_once()
    assert "deleted 2 expired request(s) that never enrolled a device" in res["actions"]
    assert {r["id"] for r in db.q("SELECT id FROM requests")} == {"fresh", "edge", "pending", "rejected"}
    assert db.get("request_audit")["never_enrolled_deleted"] == 2
    client.app_ref.state.maintenance.run_once()
    assert db.get("request_audit")["never_enrolled_deleted"] == 2
    # their links: a friendly "expired" page, and the enrolment token is gone
    page = client.get("/r/gone1")
    assert page.status_code == 404 and "انتهت صلاحية هذا الرابط" in page.text
    assert client.post("/enroll?token=tok-gone1", content=b"x").status_code == 403
    login(client)
    assert "حُذفت بعد انتهاء صلاحيتها: 2" in client.get("/admin").text


# --- UDIDs: one canonical form ----------------------------------------------------------------------
def test_device_answer_udid_is_canonical_ascii():
    body = plistlib.dumps({"UDID": " 00008140-000a1b2c3d4e5f60 ", "PRODUCT": "iPhone17,1"})
    assert mobileconfig.parse_device_response(body)["udid"] == "00008140-000A1B2C3D4E5F60"
    for bad in ("00008140-٠٠٠١", "ＡＢＣ", "", "a b"):
        with pytest.raises(ValueError):
            mobileconfig.parse_device_response(plistlib.dumps({"UDID": bad}))


def test_case_differences_between_device_and_apple_do_not_matter(client, monkeypatch):
    original = FakeASC.enabled_ios_devices

    def lower_case_listing(self):  # App Store Connect answering in another case than the device reported
        return [{**d, "attributes": {**d["attributes"], "udid": d["attributes"]["udid"].lower()}}
                for d in original(self)]
    monkeypatch.setattr(FakeASC, "enabled_ios_devices", lower_case_listing)
    rid, build = ready_request(client, udid="00008140-000000000000abcd")
    db = client.app_ref.state.db
    assert build["udids"] == ["00008140-000000000000ABCD"]
    assert db.one("SELECT udid FROM devices")["udid"] == "00008140-000000000000ABCD"
    assert db.one("SELECT udid FROM requests WHERE id=?", (rid,))["udid"] == "00008140-000000000000ABCD"
    assert client.get(f"/b/{build['id']}/A.ipa?t={rid}").status_code == 200
    # the stored profiles still match the (canonical) device list: reused, not recreated
    again = rebuild(client)
    assert again["profiles"] == build["profiles"]
    assert "profiles unchanged; reusing them" in "\n".join(db.get("job")["log"])


def test_migration_makes_stored_udids_canonical(settings):
    db = DB(settings.data_dir / "ota.sqlite3")
    rows = [("abc1", "registered", "ASC1", 5), ("ABC1", "approved", None, 9),  # same device, two cases
            ("def2", "removed", None, 1), ("GHI3", "registered", "ASC3", 1)]
    for u, st, asc, at in rows:
        db.x("INSERT INTO devices(udid,name,state,asc_id,created_at,updated_at) VALUES(?,?,?,?,?,?)",
             (u, u, st, asc, at, at))
    db.x("INSERT INTO requests(id,enroll_token,created_at,updated_at,status,udid) VALUES('r','t',0,0,'ready','abc1')")
    db.put("current_build", {"id": "b", "udids": ["abc1", "GHI3"]})
    db.put("profiles", {"app": {"id": "P", "udids": ["abc1", "GHI3"], "file": "x"}})
    assert udids.migrate(db) > 0
    assert {r["udid"]: (r["state"], r["asc_id"]) for r in db.q("SELECT * FROM devices")} == {
        "ABC1": ("registered", "ASC1"), "DEF2": ("removed", None), "GHI3": ("registered", "ASC3")}
    assert db.one("SELECT udid FROM requests")["udid"] == "ABC1"
    assert db.get("current_build")["udids"] == ["ABC1", "GHI3"]
    assert db.get("profiles")["app"] == {"id": "P", "udids": ["ABC1", "GHI3"], "file": "x"}
    assert udids.migrate(db) == 0  # idempotent
    # the server runs it at start
    db.x("UPDATE requests SET udid='abc1'")
    web.create_app(settings)
    assert DB(settings.data_dir / "ota.sqlite3").one("SELECT udid FROM requests")["udid"] == "ABC1"


# --- Apple's Retry-After ---------------------------------------------------------------------------
def test_retry_after_is_capped(ec_key_pem):
    sleeps = []
    responses = [lambda r: httpx.Response(429, headers={"Retry-After": "86400"}, json={"errors": []}),
                 lambda r: httpx.Response(503, headers={"Retry-After": "99999999999999999999"}, json={}),
                 lambda r: httpx.Response(429, headers={"Retry-After": "3"}, json={}),
                 lambda r: httpx.Response(200, json={"data": [], "links": {}})]
    api = FakeAPI({("GET", "/v1/devices"): responses})
    c = ASCClient("iss", "kid", ec_key_pem[1], transport=httpx.MockTransport(api), sleep=sleeps.append)
    assert c.list_devices() == []
    assert sleeps == [MAX_RETRY_AFTER, MAX_RETRY_AFTER, 3.0] and MAX_RETRY_AFTER == 120
