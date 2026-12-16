"""Owner alerts (ota/alerts.py): what triggers each one, Telegram only when configured, once a day per kind."""
import dataclasses
import datetime as dt
from types import SimpleNamespace

import pytest

from ota import alerts, notify
from ota.db import DB
from test_latest_maintenance import StubASC, env  # noqa: F401
from test_web_flow import client, login, signed_calls  # noqa: F401

NOW = dt.datetime(2026, 12, 17, 12, 0, tzinfo=dt.timezone.utc)
AT = NOW.timestamp()
FAR = (NOW + dt.timedelta(days=300)).isoformat()


class FakeGrace:
    def __init__(self, until, active=True):
        self._until, self._active = until, active

    def active(self, at=None):
        return self._active

    def until(self):
        return self._until


@pytest.fixture
def db(settings):
    return DB(settings.data_dir / "ota.sqlite3")


@pytest.fixture
def tg(settings):
    return dataclasses.replace(settings, telegram_bot_token="123:abc", telegram_chat_id="42")


@pytest.fixture(autouse=True)
def no_real_telegram(monkeypatch):
    """Nothing in these tests may reach api.telegram.org."""
    sent = []
    monkeypatch.setattr(notify.httpx, "post", lambda *a, **k: sent.append((a, k)))
    return sent


@pytest.fixture
def cert(monkeypatch):
    state = {"expires": NOW + dt.timedelta(days=300)}
    monkeypatch.setattr(alerts.certs, "load", lambda d: SimpleNamespace(expires=state["expires"]))
    return state


def kinds(found):
    return sorted(a["kind"] for a in found)


# --- pure decisions ---------------------------------------------------------------------------------
def test_job_alert():
    assert alerts.job_alert(None) is None
    assert alerts.job_alert({"state": "ok"}) is None
    a = alerts.job_alert({"state": "failed", "error": "signature check failed"})
    assert a["kind"] == "job_failed" and "signature check failed" in a["text"]


def test_grace_alert_only_within_three_days():
    assert alerts.grace_alert(True, AT + 4 * 86400, AT) is None
    a = alerts.grace_alert(True, AT + 2 * 86400 + 60, AT)
    assert a["kind"] == "grace_ending" and "2 يوم" in a["text"]
    assert alerts.grace_alert(False, AT + 3600, AT) is None   # already ended: nothing to warn about


def test_slots_alert():
    assert alerts.slots_alert(None, 100) is None
    assert alerts.slots_alert({"counts": {"IPHONE": 89}}, 100) is None
    a = alerts.slots_alert({"counts": {"IPHONE": 90, "IPAD": 3}}, 100)
    assert a["kind"] == "device_slots" and "المتبقي 10" in a["text"] and "آيباد" not in a["text"]
    assert "المتبقي 0" in alerts.slots_alert({"counts": {"IPAD": 104}}, 100)["text"]


def test_expiry_alert():
    far = NOW + dt.timedelta(days=60)
    assert alerts.expiry_alert(far, {"app": {"expires": far.isoformat()}}, NOW) is None
    a = alerts.expiry_alert(NOW + dt.timedelta(days=20), {"app": {"expires": far.isoformat()}}, NOW)
    assert a["kind"] == "expiry" and "شهادة التوزيع" in a["text"]
    b = alerts.expiry_alert(far, {"app.widget": {"expires": (NOW + dt.timedelta(days=5)).isoformat()}}, NOW)
    assert "app.widget" in b["text"] and "شهادة" not in b["text"]
    assert alerts.expiry_alert(None, {"app": {"expires": "garbage"}}, NOW) is None


def test_maintenance_alert_needs_two_in_a_row():
    assert alerts.maintenance_alert({"state": "failed", "failed_streak": 1, "errors": ["x"]}) is None
    a = alerts.maintenance_alert({"state": "failed", "failed_streak": 2, "errors": ["backup: disk full"]})
    assert a["kind"] == "maintenance" and "disk full" in a["text"]


# --- evaluate / check -------------------------------------------------------------------------------
def _all_bad(db):
    db.put("job", {"state": "failed", "error": "App Store Connect: HTTP 500"})
    db.put("device_counts", {"counts": {"IPHONE": 95}, "at": AT})
    db.put("current_build", {"id": "cur", "profiles": {"app": {"expires": (NOW + dt.timedelta(days=10)).isoformat()}}})
    db.put("maintenance", {"state": "failed", "failed_streak": 2, "errors": ["renewal: boom"]})


def test_evaluate_lists_everything(settings, db, cert):
    assert alerts.evaluate(settings, db, FakeGrace(AT + 30 * 86400), AT) == []
    _all_bad(db)
    found = alerts.evaluate(settings, db, FakeGrace(AT + 86400), AT)
    assert kinds(found) == ["device_slots", "expiry", "grace_ending", "job_failed", "maintenance"]


def test_without_telegram_nothing_is_sent(settings, db, cert):
    _all_bad(db)
    sent = []
    active = alerts.check(settings, db, FakeGrace(AT + 86400), AT, send=lambda s, t: sent.append(t))
    assert len(active) == 5 and sent == []
    assert len(db.get("alerts")["active"]) == 5


def test_telegram_once_a_day_per_kind(tg, db, cert):
    _all_bad(db)
    sent = []
    send = lambda s, t: sent.append(t)  # noqa: E731
    alerts.check(tg, db, None, AT, send=send)
    assert len(sent) == 4 and all("/admin" in t for t in sent)
    alerts.check(tg, db, None, AT + 3600, send=send)          # same day: nothing again
    assert len(sent) == 4
    alerts.check(tg, db, FakeGrace(AT + 86400), AT + 7200, send=send)  # a new kind still goes out at once
    assert len(sent) == 5 and "فترة السماح" in sent[-1]
    alerts.check(tg, db, None, AT + 86400 + 1, send=send)     # a day later: the ones still active, again
    assert len(sent) == 9


def test_default_sender_posts_to_telegram(tg, db, cert, no_real_telegram, monkeypatch):
    class SyncThread:
        def __init__(self, target, daemon=None):
            self.target = target

        def start(self):
            self.target()
    monkeypatch.setattr(notify.threading, "Thread", SyncThread)
    db.put("job", {"state": "failed", "error": "boom"})
    alerts.check(tg, db, None, AT)
    assert len(no_real_telegram) == 1
    (url,), kw = no_real_telegram[0]
    assert url.endswith("/sendMessage") and kw["json"]["chat_id"] == "42" and "boom" in kw["json"]["text"]


def test_check_never_raises(settings, db, monkeypatch):
    monkeypatch.setattr(alerts, "evaluate", lambda *a, **k: 1 / 0)
    assert alerts.check(settings, db) == []


# --- wiring -----------------------------------------------------------------------------------------
def test_maintenance_counts_failures_in_a_row_and_alerts(env, monkeypatch):  # noqa: F811
    mt, _, db, _ = env(StubASC(fail=True))
    calls = []
    mt.after_run = lambda: calls.append(1)
    assert mt.run_once()["failed_streak"] == 1
    assert mt.run_once()["failed_streak"] == 2
    assert alerts.maintenance_alert(db.get("maintenance"))["kind"] == "maintenance"
    assert calls == [1, 1]
    mt2, _, db2, _ = env(StubASC())
    assert mt2.run_once()["failed_streak"] == 0


def test_failed_job_runs_the_alert_hook(client):  # noqa: F811
    app = client.app_ref
    seen = []
    app.state.pipeline.on_failure = lambda: seen.append(app.state.db.get("job")["state"])
    app.state.pipeline.run_once()  # no base IPA uploaded: the job fails
    assert seen == ["failed"]


def test_admin_shows_alerts_prominently(client):  # noqa: F811
    login(client)
    db = client.app_ref.state.db
    assert "owner-alerts" not in client.get("/admin").text
    db.put("job", {"state": "failed", "error": "signature check failed"})
    page = client.get("/admin").text
    assert 'id="owner-alerts"' in page and "فشلت مهمة البناء" in page and "Telegram غير مضبوط" in page
