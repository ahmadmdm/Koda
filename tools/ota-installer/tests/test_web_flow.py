"""Whole flow through the HTTP API with the simulated App Store Connect; rcodesign is stubbed here
(the real signing is covered by test_e2e_resign.py)."""
import io
import plistlib
import re
import zipfile
from urllib.parse import unquote

import pytest
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.serialization import pkcs7
from fastapi.testclient import TestClient

from conftest import ADMIN_PW, self_signed
from ota import signer, web


def tiny_ipa() -> bytes:
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as z:
        def info(bid, exe):
            return plistlib.dumps({"CFBundleIdentifier": bid, "CFBundleExecutable": exe,
                                   "CFBundleShortVersionString": "5.4", "CFBundleVersion": "7",
                                   "MinimumOSVersion": "26.1"})
        z.writestr("Payload/Koda.app/Info.plist", info("com.koda.ios.t45n44", "Koda"))
        z.writestr("Payload/Koda.app/Koda", b"\0")
        for name, bid in (("KodaWidgetExtension", "com.koda.ios.t45n44.widget"),
                          ("KodaShareExtension", "com.koda.ios.t45n44.share")):
            z.writestr(f"Payload/Koda.app/PlugIns/{name}.appex/Info.plist", info(bid, name))
            z.writestr(f"Payload/Koda.app/PlugIns/{name}.appex/{name}", b"\0")
    return buf.getvalue()


def device_body(udid, token, name="iPhone Sara"):
    _, _, cert, key = self_signed("device")
    pl = plistlib.dumps({"UDID": udid, "PRODUCT": "iPhone17,1", "VERSION": "23C55", "DEVICE_NAME": name,
                         "CHALLENGE": token})
    return (pkcs7.PKCS7SignatureBuilder().set_data(pl).add_signer(cert, key, hashes.SHA256())
            .sign(serialization.Encoding.DER, [pkcs7.PKCS7Options.Binary]))


@pytest.fixture
def signed_calls(monkeypatch):
    calls = []

    def fake_sign(bundles, profiles, entitlements, key_pem, cert_pem, workdir, rcodesign="rcodesign", team_id=None, chain_pem=None):
        for b in bundles:
            (b.path / "embedded.mobileprovision").write_bytes(profiles[b.bundle_id])
        calls.append({b.bundle_id: entitlements[b.bundle_id] for b in bundles})

    monkeypatch.setattr(signer, "sign_bundles", fake_sign)
    monkeypatch.setattr(signer, "verify_bundle", lambda *a, **k: [])
    return calls


@pytest.fixture
def client(settings, signed_calls):
    app = web.create_app(settings)
    c = TestClient(app, base_url="https://ota.example.test")
    c.app_ref = app
    return c


def login(c):
    r = c.post("/admin/login", data={"password": ADMIN_PW}, follow_redirects=False)
    assert r.status_code == 303
    page = c.get("/admin").text
    return re.search(r'name="csrf" value="([0-9a-f]+)"', page).group(1)


def start_request(c, code=""):
    r = c.post("/request", data={"name": "سارة", "code": code}, follow_redirects=False)
    assert r.status_code == 303, r.text
    rid = r.headers["location"].rsplit("/", 1)[1]
    mc = c.get(f"/r/{rid}/enroll.mobileconfig")
    assert mc.status_code == 200 and mc.headers["content-type"] == "application/x-apple-aspen-config"
    token = plistlib.loads(mc.content)["PayloadContent"]["Challenge"]
    return rid, token


def upload(c):
    r = c.post("/admin/api/upload", content=tiny_ipa(), headers={"Authorization": f"Bearer {ADMIN_PW}"})
    assert r.status_code == 200, r.text
    c.app_ref.state.pipeline.wait()


def test_pages_render_arabic_rtl(client):
    r = client.get("/")
    assert r.status_code == 200
    assert '<html lang="ar" dir="rtl">' in r.text and "رمز الدعوة" in r.text
    assert "default-src 'self'" in r.headers["content-security-policy"]
    assert client.get("/static/icon-512.png").status_code == 200
    assert client.get("/admin").status_code == 200 and "كلمة المرور" in client.get("/admin").text


def test_full_flow_with_approval(client, signed_calls):
    upload(client)
    rid, token = start_request(client)
    assert "ثبّت ملف التسجيل" in client.get(f"/r/{rid}").text

    r = client.post(f"/enroll?token={token}", content=device_body("00008140-000A1B2C3D4E5F60", token),
                    follow_redirects=False)
    assert r.status_code == 301 and r.headers["location"] == f"/r/{rid}"
    assert client.get(f"/api/r/{rid}").json()["status"] == "pending"
    # token is one-time
    assert client.post(f"/enroll?token={token}", content=device_body("X", token)).status_code == 403
    assert client.get(f"/r/{rid}/enroll.mobileconfig").status_code == 410

    csrf = login(client)
    assert "iPhone Sara" in client.get("/admin").text
    assert client.post(f"/admin/requests/{rid}/approve", data={"csrf": "wrong"}).status_code == 403
    r = client.post(f"/admin/requests/{rid}/approve", data={"csrf": csrf}, follow_redirects=False)
    assert r.status_code == 303
    client.app_ref.state.pipeline.wait()

    st = client.get(f"/api/r/{rid}").json()
    assert st["status"] == "ready", client.app_ref.state.db.get("job")
    page = client.get(f"/i/{rid}").text
    m = re.search(r'href="(itms-services://[^"]+)"', page)
    assert m and "download-manifest" in m.group(1)
    build = client.app_ref.state.db.get("current_build")
    # the install link is this request's own: its token rides on the manifest URL and on the IPA URL
    manifest_url = unquote(m.group(1).split("url=", 1)[1])
    assert manifest_url == f"https://ota.example.test/b/{build['id']}/manifest.plist?t={rid}"
    man = plistlib.loads(client.get(manifest_url).content)
    ipa_url = man["items"][0]["assets"][0]["url"]
    assert ipa_url == f"https://ota.example.test/b/{build['id']}/A.ipa?t={rid}"
    ipa = client.get(ipa_url)
    assert ipa.status_code == 200
    with zipfile.ZipFile(io.BytesIO(ipa.content)) as z:
        assert "Payload/Koda.app/embedded.mobileprovision" in z.namelist()
        assert "Payload/Koda.app/PlugIns/KodaWidgetExtension.appex/embedded.mobileprovision" in z.namelist()
        # the update key went into the app (and only the app), the same key the server checks
        assert z.read("Payload/Koda.app/OTAKey.txt").decode() == client.app_ref.state.settings.app_key()
        assert not [n for n in z.namelist() if n.endswith("OTAKey.txt") and n != "Payload/Koda.app/OTAKey.txt"]
    assert build["ota_key"] is True
    # without the token: nothing
    assert client.get(f"/b/{build['id']}/manifest.plist").status_code == 404
    assert client.get(f"/b/{build['id']}/A.ipa").status_code == 404
    # entitlements handed to the signer
    e = signed_calls[-1]
    assert e["com.koda.ios.t45n44"]["com.apple.developer.siri"] is True
    assert "com.apple.developer.siri" not in e["com.koda.ios.t45n44.widget"]
    assert all(v["get-task-allow"] is False for v in e.values())
    assert all("keychain-access-groups" not in v for v in e.values())


def test_invite_code_auto_approves_and_is_single_use(client):
    upload(client)
    csrf = login(client)
    r = client.post("/admin/invites", data={"csrf": csrf, "max_uses": 1, "label": "x", "days": 7},
                    follow_redirects=False)
    code = re.search(r"code%3D([A-Z0-9]+)|code=([A-Z0-9]+)", r.headers["location"])
    code = code.group(1) or code.group(2)
    rid, token = start_request(client, code)
    client.post(f"/enroll?token={token}", content=device_body("00008140-0000000000000001", token),
                follow_redirects=False)
    client.app_ref.state.pipeline.wait()
    assert client.get(f"/api/r/{rid}").json()["status"] == "ready"
    r = client.post("/request", data={"name": "x", "code": code}, follow_redirects=False)
    assert r.status_code == 400  # used up


def test_reject(client):
    rid, token = start_request(client)
    client.post(f"/enroll?token={token}", content=device_body("00008140-0000000000000002", token))
    csrf = login(client)
    client.post(f"/admin/requests/{rid}/reject", data={"csrf": csrf})
    assert client.get(f"/api/r/{rid}").json()["status"] == "rejected"


def test_job_failure_keeps_last_good_build(client, monkeypatch):
    upload(client)
    rid, token = start_request(client)
    client.post(f"/enroll?token={token}", content=device_body("00008140-0000000000000003", token))
    csrf = login(client)
    client.post(f"/admin/requests/{rid}/approve", data={"csrf": csrf})
    client.app_ref.state.pipeline.wait()
    good = client.app_ref.state.db.get("current_build")

    def boom(*a, **k):
        raise signer.SignError("rcodesign exploded")
    monkeypatch.setattr(signer, "sign_bundles", boom)
    client.post("/admin/rebuild", data={"csrf": csrf})
    client.app_ref.state.pipeline.wait()
    db = client.app_ref.state.db
    assert db.get("job")["state"] == "failed" and "exploded" in db.get("job")["error"]
    assert db.get("current_build") == good
    assert client.get(f"/b/{good['id']}/A.ipa?t={rid}").status_code == 200
    assert "exploded" in client.get("/admin").text


def test_admin_login_rate_limited_and_cookie_flags(settings, signed_calls):
    settings.secure_cookies = True
    c = TestClient(web.create_app(settings), base_url="https://ota.example.test")
    for _ in range(5):
        assert c.post("/admin/login", data={"password": "wrong"}).status_code == 401
    assert c.post("/admin/login", data={"password": ADMIN_PW}).status_code == 429
    c2 = TestClient(web.create_app(settings), base_url="https://ota.example.test")
    r = c2.post("/admin/login", data={"password": ADMIN_PW}, follow_redirects=False)
    cookie = r.headers["set-cookie"].lower()
    assert "httponly" in cookie and "secure" in cookie and "samesite=strict" in cookie


def test_admin_api_needs_bearer(client):
    assert client.post("/admin/api/upload", content=b"x").status_code == 401
    assert client.post("/admin/api/upload", content=b"x", headers={"Authorization": "Bearer nope"}).status_code == 401
    r = client.post("/admin/api/upload", content=b"not a zip", headers={"Authorization": f"Bearer {ADMIN_PW}"})
    assert r.status_code == 400
    assert client.post("/admin/rebuild", data={"csrf": "x"}).status_code == 401


def test_job_coalescing(settings, signed_calls):
    app = web.create_app(settings)
    p = app.state.pipeline
    runs = []
    import threading
    gate = threading.Event()

    def slow():
        runs.append(1)
        gate.wait(5)
        return True
    p.run_once = slow
    for _ in range(5):
        p.request("x")
    gate.set()
    p.wait()
    assert len(runs) in (1, 2)  # the first run plus at most one coalesced rerun


def test_client_ip_from_cloudflare_header_only_when_trusted(settings, signed_calls):
    for trusted, expected in ((False, "testclient"), (True, "198.51.100.7")):
        settings.trust_cf_ip = trusted
        app = web.create_app(settings)
        c = TestClient(app, base_url="https://ota.example.test")
        r = c.post("/request", data={"name": "x"}, headers={"CF-Connecting-IP": "198.51.100.7"}, follow_redirects=False)
        rid = r.headers["location"].rsplit("/", 1)[1]
        assert app.state.db.one("SELECT ip FROM requests WHERE id=?", (rid,))["ip"] == expected


def test_ipa_download_supports_head_and_range(client):
    upload(client)
    rid, token = start_request(client)
    client.post(f"/enroll?token={token}", content=device_body("00008140-0000000000000009", token))
    csrf = login(client)
    client.post(f"/admin/requests/{rid}/approve", data={"csrf": csrf})
    client.app_ref.state.pipeline.wait()
    bid = client.app_ref.state.db.get("current_build")["id"]
    h = client.head(f"/b/{bid}/A.ipa?t={rid}")
    assert h.status_code == 200 and h.headers["content-type"] == "application/octet-stream"
    assert int(h.headers["content-length"]) > 0 and h.headers["accept-ranges"] == "bytes"
    r = client.get(f"/b/{bid}/A.ipa?t={rid}", headers={"Range": "bytes=0-9"})
    assert r.status_code == 206 and len(r.content) == 10
    assert client.head(f"/b/{bid}/A.ipa").status_code == 404
