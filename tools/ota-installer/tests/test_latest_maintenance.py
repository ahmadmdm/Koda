"""/api/latest and the background maintenance (renewal, device sync, backups, build cleanup)."""
import datetime as dt
import os
import sqlite3
import time
from types import SimpleNamespace
from urllib.parse import quote, unquote

import pytest

from conftest import ADMIN_PW
from ota import maintenance as m
from ota.asc import ASCError
from ota.db import DB
from test_web_flow import client, device_body, login, signed_calls, start_request, tiny_ipa  # noqa: F401

NOW = dt.datetime(2026, 12, 11, 12, 0, tzinfo=dt.timezone.utc)


# --- /api/latest -----------------------------------------------------------------------------------
def test_latest_404_without_build(client):
    r = client.get("/api/latest")
    assert r.status_code == 404
    assert r.json() == {"error": "no build"}
    assert r.headers["cache-control"] == "no-store"


def _publish(client, notes="إصلاحات وتحسينات"):
    r = client.post(f"/admin/api/upload?notes={quote(notes)}", content=tiny_ipa(),
                    headers={"Authorization": f"Bearer {ADMIN_PW}"})
    assert r.status_code == 200, r.text
    client.app_ref.state.pipeline.wait()
    rid, token = start_request(client)
    client.post(f"/enroll?token={token}", content=device_body("00008140-00000000000000AA", token))
    csrf = login(client)
    client.post(f"/admin/requests/{rid}/approve", data={"csrf": csrf})
    client.app_ref.state.pipeline.wait()
    build = client.app_ref.state.db.get("current_build")
    assert build, client.app_ref.state.db.get("job")
    return build, csrf


def test_latest_reports_current_build(client):
    build, _ = _publish(client)
    key = client.app_ref.state.settings.app_key()
    r = client.get("/api/latest", headers={"X-OTA-Key": key})
    assert r.status_code == 200
    assert r.headers["cache-control"] == "no-store" and r.headers["vary"] == "X-OTA-Key"
    j = r.json()
    assert list(j) == ["version", "build", "manifest_url", "itms_url", "published_at", "notes"]
    assert j["version"] == "5.4" and j["build"] == "7"
    assert j["manifest_url"] == f"https://ota.example.test/b/{build['id']}/manifest.plist?k={key}"
    assert j["itms_url"].startswith("itms-services://?action=download-manifest&url=https%3A%2F%2F")
    assert unquote(j["itms_url"].split("url=", 1)[1]) == j["manifest_url"]
    assert j["notes"] == "إصلاحات وتحسينات"
    dt.datetime.strptime(j["published_at"], "%Y-%m-%dT%H:%M:%SZ")
    # nothing about devices, profiles or certificates
    assert "00008140" not in r.text and "udid" not in r.text.lower() and "profile" not in r.text.lower()
    assert client.get(j["manifest_url"]).status_code == 200
    # a stranger, once no keyless grace is left: the version and the notes, nothing to download with
    client.app_ref.state.grace.end_now()
    j = client.get("/api/latest").json()
    assert list(j) == ["version", "build", "published_at", "notes"] and j["build"] == "7"


def test_latest_notes_from_header_and_null_when_empty(client):
    r = client.post("/admin/api/upload", content=tiny_ipa(),
                    headers={"Authorization": f"Bearer {ADMIN_PW}", "X-OTA-Notes": quote("سطر\nثانٍ")})
    assert r.status_code == 200
    client.app_ref.state.pipeline.wait()
    assert client.app_ref.state.db.get("base_ipa")["notes"] == "سطر\nثانٍ"
    db = client.app_ref.state.db
    db.put("current_build", {"id": "abc", "version": "1.0", "build": "3", "created": 0})
    assert client.get("/api/latest").json()["notes"] is None


def test_admin_shows_maintenance_and_manual_run(client):
    _, csrf = _publish(client)
    assert "لم تعمل بعد" in client.get("/admin").text
    r = client.post("/admin/maintenance", data={"csrf": csrf}, follow_redirects=False)
    assert r.status_code == 303
    mt = client.app_ref.state.maintenance
    for _ in range(100):
        if (client.app_ref.state.db.get("maintenance") or {}).get("state") in ("ok", "failed"):
            break
        time.sleep(0.05)
    res = client.app_ref.state.db.get("maintenance")
    assert res["state"] == "ok", res
    assert any("are current" in a for a in res["actions"])
    assert not mt.busy
    page = client.get("/admin").text
    assert "آخر صيانة" in page and "نجحت" in page and "certificate, profiles and devices are current" in page


def test_renewal_request_forces_new_profiles(client):
    build, _ = _publish(client)
    p = client.app_ref.state.pipeline
    p.request_renewal("test")
    p.wait()
    new = client.app_ref.state.db.get("current_build")
    assert new["id"] != build["id"]
    assert {v["id"] for v in new["profiles"].values()}.isdisjoint({v["id"] for v in build["profiles"].values()})
    assert client.app_ref.state.db.get("previous_build")["id"] == build["id"]
    assert p.renew_profiles is False
    # a plain rebuild afterwards reuses them again
    p.request("again")
    p.wait()
    assert client.app_ref.state.db.get("current_build")["profiles"] == new["profiles"]


# --- pure decisions --------------------------------------------------------------------------------
def test_certificate_reasons():
    assert m.certificate_reasons(NOW + dt.timedelta(days=200), True, NOW) == []
    assert "expires" in m.certificate_reasons(NOW + dt.timedelta(days=14), True, NOW)[0]
    assert "expires" in m.certificate_reasons(NOW + dt.timedelta(days=3), True, NOW)[0]
    assert "revoked" in m.certificate_reasons(NOW + dt.timedelta(days=200), False, NOW)[0]
    assert m.certificate_reasons(None, False, NOW) == ["no distribution certificate stored"]


def _asc_prof(pid, state="ACTIVE", days=300):
    return {"id": pid, "attributes": {"profileState": state,
                                      "expirationDate": (NOW + dt.timedelta(days=days)).isoformat()}}


def test_profile_reasons():
    current = {"app": {"id": "P1", "expires": (NOW + dt.timedelta(days=300)).isoformat()},
               "app.widget": {"id": "P2", "expires": (NOW + dt.timedelta(days=300)).isoformat()}}
    assert m.profile_reasons(current, [_asc_prof("P1"), _asc_prof("P2")], NOW) == []
    r = m.profile_reasons(current, [_asc_prof("P1")], NOW)
    assert r == ["profile for app.widget is missing in App Store Connect"]
    r = m.profile_reasons(current, [_asc_prof("P1", "INVALID"), _asc_prof("P2")], NOW)
    assert r == ["profile for app is INVALID"]
    r = m.profile_reasons(current, [_asc_prof("P1", days=10), _asc_prof("P2")], NOW)
    assert len(r) == 1 and "app expires" in r[0]
    # no expiry in the listing -> the stored one counts
    short = {"app": {"id": "P1", "expires": (NOW + dt.timedelta(days=5)).isoformat()}}
    assert m.profile_reasons(short, [{"id": "P1", "attributes": {}}], NOW)
    assert m.profile_reasons({}, [], NOW) == ["no current profiles"]


def test_device_changes_and_backup_due():
    assert m.device_changes(["A", "B"], ["b", "a"]) == (set(), set())
    assert m.device_changes(["A", "B"], ["A", "C"]) == ({"c"}, {"b"})
    assert m.backup_due(None, 1000)
    assert not m.backup_due(1000, 1000 + 3600)
    assert m.backup_due(1000, 1000 + 24 * 3600)


def test_builds_to_delete(tmp_path):
    dirs = []
    for i, name in enumerate(["old1", "old2", "prev", "cur"]):
        d = tmp_path / name
        d.mkdir()
        os.utime(d, (1000 + i, 1000 + i))
        dirs.append(d)
    assert {d.name for d in m.builds_to_delete(dirs, {"cur", "prev"})} == {"old1", "old2"}
    # previous unknown: keep the newest other one
    assert {d.name for d in m.builds_to_delete(dirs, {"cur", None})} == {"old1", "old2"}
    assert m.builds_to_delete(dirs[3:], {"cur", None}) == []


# --- runner with a mocked App Store Connect --------------------------------------------------------
class StubASC:
    def __init__(self, udids=("U1", "U2"), profiles=None, cert_ok=True, fail=False):
        self.udids, self.cert_ok, self.fail = list(udids), cert_ok, fail
        self.profiles = profiles if profiles is not None else [_asc_prof("P1"), _asc_prof("P2")]

    def _check(self):
        if self.fail:
            raise ASCError(500, "App Store Connect: list devices failed (HTTP 500)")

    def get_certificate(self, cid):
        self._check()
        return {"id": cid} if self.cert_ok else None

    def list_profiles(self, prefix):
        self._check()
        return self.profiles

    def enabled_ios_devices(self):
        self._check()
        return [{"id": u, "attributes": {"udid": u}} for u in self.udids]

    def device_counts(self):
        return {"IPHONE": len(self.udids)}


class StubPipeline:
    def __init__(self, asc):
        self.asc_factory = lambda: asc
        self.busy = False
        self.requests, self.renewals = [], []

    def request(self, reason=""):
        self.requests.append(reason)

    def request_renewal(self, reason=""):
        self.renewals.append(reason)


@pytest.fixture
def env(settings, monkeypatch):
    db = DB(settings.data_dir / "ota.sqlite3")
    (settings.data_dir / "uploads" / "base.ipa").write_bytes(b"x")
    later = dt.datetime.now(dt.timezone.utc) + dt.timedelta(days=300)
    db.put("current_build", {"id": "cur", "version": "5.4", "build": "7", "created": 1, "udids": ["U1", "U2"],
                             "profiles": {"app": {"id": "P1", "expires": later.isoformat()},
                                          "app.widget": {"id": "P2", "expires": later.isoformat()}}})
    db.put("previous_build", {"id": "prev"})
    ident = SimpleNamespace(cert_id="C1", expires=later)
    monkeypatch.setattr(m.certs, "load", lambda d: ident)

    def make(asc):
        p = StubPipeline(asc)
        return m.Maintenance(settings, db, p), p, db, ident
    return make


def test_run_nothing_to_renew_makes_backup(env, settings):
    mt, p, db, _ = env(StubASC())
    res = mt.run_once()
    assert res["state"] == "ok" and res["errors"] == []
    assert p.requests == [] and p.renewals == []
    backups = list((settings.data_dir / "backups").glob("ota-*.sqlite3"))
    assert len(backups) == 1
    with sqlite3.connect(backups[0]) as b:
        assert b.execute("SELECT v FROM kv WHERE k='current_build'").fetchone()
    # a second run the same day: no second backup
    mt.run_once()
    assert len(list((settings.data_dir / "backups").glob("ota-*.sqlite3"))) == 1
    assert db.get("device_counts")["counts"] == {"IPHONE": 2}


@pytest.mark.parametrize("asc,cert_days", [
    (StubASC(profiles=[_asc_prof("P1", days=5)]), 300),   # P2 missing, P1 expiring
    (StubASC(profiles=[{"id": "P1", "attributes": {"profileState": "INVALID"}}, {"id": "P2", "attributes": {}}]), 300),
    (StubASC(cert_ok=False), 300),
    (StubASC(), 10),
])
def test_run_renews_when_needed(env, asc, cert_days):
    mt, p, db, ident = env(asc)
    ident.expires = dt.datetime.now(dt.timezone.utc) + dt.timedelta(days=cert_days)
    res = mt.run_once()
    assert p.renewals == ["maintenance renewal"] and p.requests == []
    assert any(a.startswith("renewal: ") for a in res["actions"])


def test_run_syncs_removed_devices(env):
    mt, p, db, _ = env(StubASC(udids=["U1"]))
    db.x("INSERT INTO devices(udid,name,state,created_at,updated_at) VALUES('U2','x','registered',0,0)")
    db.x("INSERT INTO requests(id,enroll_token,created_at,updated_at,status,udid) "
         "VALUES('r1','t1',0,0,'ready','U2')")
    res = mt.run_once()
    assert p.requests == ["maintenance device sync"] and p.renewals == []
    assert db.one("SELECT state FROM devices WHERE udid='U2'")["state"] == "removed"
    assert db.one("SELECT status FROM requests WHERE id='r1'")["status"] == "rejected"
    assert any("+0 / -1" in a for a in res["actions"])
    # re-enabled by the owner in App Store Connect -> registered again, and rebuilt (+1)
    mt2, p2, _, _ = env(StubASC(udids=["U1", "U2", "U3"]))
    mt2.run_once()
    assert db.one("SELECT state FROM devices WHERE udid='U2'")["state"] == "registered"
    assert p2.requests == ["maintenance device sync"]


def test_run_records_errors_and_still_backs_up_and_cleans(env, settings):
    mt, p, db, _ = env(StubASC(fail=True))
    builds = settings.data_dir / "builds"
    for i, name in enumerate(["older", "prev", "cur"]):
        (builds / name).mkdir()
        os.utime(builds / name, (1000 + i, 1000 + i))
    res = mt.run_once()  # must not raise
    assert res["state"] == "failed" and "HTTP 500" in res["errors"][0]
    assert sorted(x.name for x in builds.iterdir()) == ["cur", "prev"]
    assert len(list((settings.data_dir / "backups").glob("ota-*.sqlite3"))) == 1
    assert db.get("maintenance")["state"] == "failed"


def test_backup_keeps_newest_14(env, settings):
    mt, _, db, _ = env(StubASC())
    folder = settings.data_dir / "backups"
    for i in range(20):
        (folder / f"ota-20250101-0000{i:02d}.sqlite3").write_bytes(b"old")
    mt.run_once()
    left = sorted(f.name for f in folder.glob("ota-*.sqlite3"))
    assert len(left) == 14 and not left[-1].startswith("ota-2025")


def test_never_two_runs_at_once(env):
    mt, _, _, _ = env(StubASC())
    with mt._run_lock:
        assert mt.busy
        assert mt.run_once() is None


def test_no_build_skips_apple_steps(env, settings):
    mt, p, db, _ = env(StubASC(fail=True))
    db.x("DELETE FROM kv WHERE k='current_build'")
    res = mt.run_once()
    assert res["state"] == "ok" and p.requests == [] and p.renewals == []
    assert any("skipped" in a for a in res["actions"])


def test_loop_starts_and_stops(env):
    mt, _, db, _ = env(StubASC())
    mt.interval = 3600
    mt.start(first_delay=0)
    for _ in range(100):
        if (db.get("maintenance") or {}).get("state") == "ok":
            break
        time.sleep(0.05)
    assert db.get("maintenance")["state"] == "ok"
    mt.stop()
    mt.thread.join(2)
    assert not mt.thread.is_alive()


def test_empty_device_list_is_not_trusted(env):
    mt, p, db, _ = env(StubASC(udids=[]))
    db.x("INSERT INTO devices(udid,name,state,created_at,updated_at) VALUES('U1','x','registered',0,0)")
    res = mt.run_once()
    assert res["state"] == "failed" and p.requests == [] and p.renewals == []
    assert db.one("SELECT state FROM devices WHERE udid='U1'")["state"] == "registered"
