"""End-to-end: re-sign a real IPA of the app with rcodesign, using the simulated App Store Connect
(throwaway CA-issued certificate + hand-made Ad Hoc-shaped profiles), then inspect the result.

    OTA_E2E_IPA=/path/A.ipa pytest -m e2e      (default: <repo>/build/ota/A.ipa from scripts/build-ipa.sh)

The result cannot install on a device (the certificate is not Apple's); that is expected.
"""
import hashlib
import os
import plistlib
import re
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

from ota import access, entitlements as ents, ipa, signer
from ota.db import DB
from ota.pipeline import Pipeline, approve_device
from ota.asc import load_client

REPO = Path(__file__).resolve().parents[3]
IPA = Path(os.environ.get("OTA_E2E_IPA", REPO / "build" / "ota" / "A.ipa"))
RCODESIGN = shutil.which(os.environ.get("RCODESIGN", "rcodesign"))
TEAM = "45N44SDC38"

pytestmark = [pytest.mark.e2e,
              pytest.mark.skipif(not (IPA.exists() and RCODESIGN), reason="needs build/ota/A.ipa and rcodesign")]


def codesign(*args):
    return subprocess.run(["codesign", *args], capture_output=True, text=True)


def test_resign_real_ipa(settings, tmp_path):
    settings.rcodesign = RCODESIGN
    shutil.copy(IPA, settings.data_dir / "uploads" / "base.ipa")
    db = DB(settings.data_dir / "ota.sqlite3")
    approve_device(db, "00008140-000E2E000E2E0001", "Test iPhone", "iPhone17,1")
    p = Pipeline(settings, db, lambda: load_client(settings))
    assert p.run_once(), db.get("job")
    build = db.get("current_build")
    key = settings.app_key()
    out_ipa = settings.data_dir / "builds" / build["id"] / "A.ipa"

    root = tmp_path / "x"
    ipa.extract(out_ipa, root)
    app = ipa.main_app(root)
    bundles = ipa.provisioned_bundles(app)
    assert sorted(b.bundle_id for b in bundles) == ["com.koda.ios.t45n44", "com.koda.ios.t45n44.share",
                                                    "com.koda.ios.t45n44.widget"]
    declared = {b["bundle_id"]: b["declared_entitlements"] for b in settings.app_config["bundles"]}
    report = []
    for b in bundles:
        prof_bytes = (b.path / "embedded.mobileprovision").read_bytes()
        prof = ents.parse_profile(prof_bytes)
        assert prof["Entitlements"]["application-identifier"] == f"{TEAM}.{b.bundle_id}"
        assert "00008140-000E2E000E2E0001" in prof["ProvisionedDevices"]
        expected = {"application-identifier": f"{TEAM}.{b.bundle_id}",
                    "com.apple.developer.team-identifier": TEAM, "get-task-allow": False,
                    **declared[b.bundle_id]}
        # pure-Python check (what the server runs on Linux); the app's must seal the update key
        sealed = {access.BUNDLE_KEY_FILE: key.encode()} if b.path == app else None
        assert signer.verify_bundle(b.path, expected, prof_bytes, sealed=sealed) == []
        exe = b.path / b.info["CFBundleExecutable"]
        v = subprocess.run([RCODESIGN, "verify", str(exe)], capture_output=True, text=True)
        report.append(f"rcodesign verify {b.rel or 'Koda.app'}: exit {v.returncode} {v.stderr.strip()[-200:]}")
        assert v.returncode == 0, v.stderr
        cms_info = subprocess.run([RCODESIGN, "extract", "cms-info", str(exe)], capture_output=True, text=True).stdout
        assert f"CN=Apple Distribution: Fake Test ({TEAM})" in cms_info
        assert "signature valid: true" in cms_info
        if sys.platform == "darwin":
            d = codesign("-dv", "--verbose=4", str(b.path))
            assert f"Identifier={b.bundle_id}" in d.stderr, d.stderr
            assert f"TeamIdentifier={TEAM}" in d.stderr
            # no "Authority=" lines: the throwaway CA is not trusted by macOS (expected)
            assert "Sealed Resources version=2" in d.stderr
            assert re.search(r"Info.plist entries=\d+", d.stderr), d.stderr
            assert "warning" not in codesign("-d", "--entitlements", "-", "--xml", str(b.path)).stderr
            e = codesign("-d", "--entitlements", "-", "--xml", str(b.path))
            assert plistlib.loads(e.stdout.encode() if e.stdout else e.stderr.encode()) == expected
            vv = codesign("--verify", "--deep", "--strict", "--verbose=2", str(b.path))
            assert vv.returncode == 0 and "valid on disk" in vv.stderr, vv.stderr
            report.append(f"codesign {b.rel or 'Koda.app'}: identifier/team/entitlements OK, --verify --deep --strict OK")
    # frameworks: signed with the same certificate, no entitlements
    for fw in (app / "Frameworks").glob("*.framework"):
        if sys.platform == "darwin":
            exe = fw / fw.stem
            cms_info = subprocess.run([RCODESIGN, "extract", "cms-info", str(exe)], capture_output=True, text=True).stdout
            assert f"CN=Apple Distribution: Fake Test ({TEAM})" in cms_info
            e = codesign("-d", "--entitlements", "-", "--xml", str(fw))
            assert not e.stdout.strip()
            report.append(f"codesign {fw.name}: signed by the same certificate")
    # executables keep their +x bit through unzip/zip
    assert os.access(app / "Koda", os.X_OK)

    # the update key: in the app (not in its extensions), the server's key, sealed by the app's signature
    key_file = app / access.BUNDLE_KEY_FILE
    assert key_file.read_text() == key and build["ota_key"] is True
    assert [p for p in app.rglob(access.BUNDLE_KEY_FILE)] == [key_file]
    files2 = plistlib.loads((app / "_CodeSignature" / "CodeResources").read_bytes())["files2"]
    assert files2[access.BUNDLE_KEY_FILE]["hash2"] == hashlib.sha256(key.encode()).digest()
    report.append("OTAKey.txt: present in Koda.app and sealed (CodeResources files2 hash2 = SHA-256)")
    if sys.platform == "darwin":
        tampered = tmp_path / "tampered" / "Koda.app"
        shutil.copytree(app, tampered, symlinks=True)
        (tampered / access.BUNDLE_KEY_FILE).write_text("x" * len(key))
        t = codesign("--verify", "--strict", str(tampered))
        assert t.returncode != 0 and "sealed resource is missing or invalid" in t.stderr, t.stderr
        report.append("codesign: changing OTAKey.txt breaks the signature (sealed resource invalid)")
    print("\n".join(report))
