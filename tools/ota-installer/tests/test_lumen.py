import io
import plistlib
import re
import zipfile
from urllib.parse import unquote

from ota import lumen
from ota.fake_apple import FakeASC
from test_download_credentials import ready_request, ipa_url_in
from test_web_flow import client, signed_calls  # noqa: F401


def test_same_registration_and_isolated_downloads(client, signed_calls, monkeypatch):
    c = client
    s = c.app_ref.state.settings
    asc = FakeASC(s)
    asc.bundles[lumen.BUNDLE_ID] = {"declared_entitlements": {}}
    monkeypatch.setattr(c.app_ref.state.pipeline, "asc_factory", lambda: asc)
    with zipfile.ZipFile(s.data_dir / "uploads" / "Lumen.ipa", "w") as z:
        info = dict(CFBundleIdentifier=lumen.SOURCE_ID, CFBundleExecutable="Lumen",
                    CFBundleVersion="1", CFBundleShortVersionString="1.0", CFBundleSupportedPlatforms=["iPhoneOS"])
        z.writestr("Payload/Lumen.app/Info.plist", plistlib.dumps(info))
        z.writestr("Payload/Lumen.app/Lumen", b"test")
    rid, build = ready_request(c)
    page = c.get("/i/" + rid)
    links = re.findall(r'href="itms-services://[^"]+?url=([^"]+)"', page.text)
    assert len(links) == 2 and rid in c.get("/").text
    assert "lumen_manifest" not in c.get("/api/latest").json()
    latest = c.get("/api/latest", headers={"X-OTA-Key": s.app_key()}).json()
    link = latest["lumen_manifest"]
    assert s.app_key() not in link
    assert c.get(link.split("?")[0]).status_code == 404
    assert c.get(link.replace("lumen.plist", "manifest.plist")).status_code == 404
    for url in [unquote(links[1]), link]:
        body = plistlib.loads(c.get(url).content)["items"][0]
        assert body["metadata"]["bundle-identifier"] == lumen.BUNDLE_ID
        package = ipa_url_in(c, url)
        assert c.get(package.split("?")[0]).status_code == 404
        assert c.get(package, headers={"Range": "bytes=0-3"}).status_code == 206
        with zipfile.ZipFile(io.BytesIO(c.get(package).content)) as z:
            assert not any(p.endswith("OTAKey.txt") for p in z.namelist())
            assert plistlib.loads(z.read("Payload/Lumen.app/Info.plist"))["CFBundleIdentifier"] == lumen.BUNDLE_ID
    assert signed_calls[-1][lumen.BUNDLE_ID]["get-task-allow"] is False
    assert build["bundle_id"] == s.app_config["main_bundle_id"]
    db = c.app_ref.state.db
    db.x("UPDATE requests SET status='rejected' WHERE id=?", (rid,))
    assert c.get(unquote(links[1])).status_code == 404
    assert rid not in c.get("/").text
    (s.data_dir / "uploads" / "Lumen.ipa").write_bytes(b"damaged")
    assert not c.app_ref.state.pipeline.run_once()
    assert db.get("current_build")["id"] == build["id"]
