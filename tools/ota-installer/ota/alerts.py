"""Owner alerts: problems that need the owner before they hurt friends' installs.

* a build job failed
* the keyless grace period (access.Grace) ends within 3 days
* 10 or fewer device slots left (per device class, Apple's yearly limit)
* the distribution certificate or a current Ad Hoc profile expires within 21 days
* background maintenance failed twice in a row

`evaluate` lists what is wrong now (shown at the top of /admin, always). `check` also sends each one to
Telegram when TELEGRAM_BOT_TOKEN and TELEGRAM_CHAT_ID are set, at most once a day per kind; when Telegram
is not configured nothing is sent and /admin is the only place they appear. kv "alerts" keeps
{"active": [...], "sent": {kind: unix time}, "checked": unix time}.

Never raises: a broken alert must not break a build, maintenance or the admin page.
"""
from __future__ import annotations

import datetime as dt
import logging
import threading

from . import certs, notify
from .db import DB, now

log = logging.getLogger("ota.alerts")

RATE_LIMIT = 24 * 3600
GRACE_WARN = dt.timedelta(days=3)
EXPIRY_WARN = dt.timedelta(days=21)
SLOTS_WARN = 10
MAINTENANCE_STREAK = 2
DEVICE_CLASSES = {"IPHONE": "آيفون", "IPAD": "آيباد"}

_lock = threading.Lock()


def _parse(v) -> dt.datetime | None:
    if isinstance(v, dt.datetime):
        return v if v.tzinfo else v.replace(tzinfo=dt.timezone.utc)
    if not v:
        return None
    try:
        t = dt.datetime.fromisoformat(str(v).replace("Z", "+00:00"))
    except ValueError:
        return None
    return t if t.tzinfo else t.replace(tzinfo=dt.timezone.utc)


def _days(delta: dt.timedelta) -> int:
    return max(0, int(delta.total_seconds() // 86400))


# --- pure decisions (unit-tested) -------------------------------------------------------------------
def job_alert(job: dict | None) -> dict | None:
    if (job or {}).get("state") != "failed":
        return None
    return {"kind": "job_failed", "text": f"فشلت مهمة البناء: {str(job.get('error') or '?')[:300]}"}


def grace_alert(active: bool, until: float | None, at: float) -> dict | None:
    if not active or until is None:
        return None
    left = dt.timedelta(seconds=until - at)
    if left > GRACE_WARN:
        return None
    end = dt.datetime.fromtimestamp(until, dt.timezone.utc)
    return {"kind": "grace_ending",
            "text": f"فترة السماح للنسخ بلا مفتاح تنتهي خلال {_days(left)} يوم ({end:%Y-%m-%d %H:%M} UTC)."}


def slots_alert(counts: dict | None, limit: int) -> dict | None:
    low = []
    for cls, name in DEVICE_CLASSES.items():
        used = int(((counts or {}).get("counts") or {}).get(cls, 0) or 0)
        if used and limit - used <= SLOTS_WARN:
            low.append(f"{name}: المتبقي {max(0, limit - used)} من {limit}")
    if not low:
        return None
    return {"kind": "device_slots", "text": "أماكن الأجهزة قاربت على النفاد — " + "، ".join(low)}


def expiry_alert(cert_expires: dt.datetime | None, profiles: dict | None, at: dt.datetime) -> dict | None:
    soon = []
    if cert_expires is not None and cert_expires - at <= EXPIRY_WARN:
        soon.append(f"شهادة التوزيع ({cert_expires:%Y-%m-%d})")
    for bundle, p in sorted((profiles or {}).items()):
        exp = _parse((p or {}).get("expires"))
        if exp is not None and exp - at <= EXPIRY_WARN:
            soon.append(f"ملف {bundle} ({exp:%Y-%m-%d})")
    if not soon:
        return None
    return {"kind": "expiry", "text": "تنتهي خلال 21 يومًا: " + "، ".join(soon)}


def maintenance_alert(maint: dict | None) -> dict | None:
    m = maint or {}
    if int(m.get("failed_streak") or 0) < MAINTENANCE_STREAK:
        return None
    errors = "; ".join(m.get("errors") or [])[:300]
    return {"kind": "maintenance", "text": f"فشلت الصيانة {m['failed_streak']} مرات متتالية: {errors}"}


def due(sent: dict, kind: str, at: float) -> bool:
    return at - float(sent.get(kind) or 0) >= RATE_LIMIT


# --- gathering + sending -----------------------------------------------------------------------------
def evaluate(settings, db: DB, grace=None, at: float | None = None) -> list[dict]:
    at = now() if at is None else at
    when = dt.datetime.fromtimestamp(at, dt.timezone.utc)
    found: list[dict | None] = [job_alert(db.get("job"))]
    if grace is not None:
        found.append(grace_alert(grace.active(at), grace.until(), at))
    found.append(slots_alert(db.get("device_counts"), settings.device_limit))
    try:
        ident = certs.load(settings.data_dir / "signing")
    except Exception as e:  # an unreadable certificate is itself worth knowing about, but not here
        log.warning("alerts: could not read the certificate: %s", type(e).__name__)
        ident = None
    found.append(expiry_alert(ident.expires if ident else None,
                              (db.get("current_build") or {}).get("profiles"), when))
    found.append(maintenance_alert(db.get("maintenance")))
    return [a for a in found if a]


def telegram_configured(settings) -> bool:
    return bool(settings.telegram_bot_token and settings.telegram_chat_id)


def check(settings, db: DB, grace=None, at: float | None = None, send=None) -> list[dict]:
    """Evaluate, record, and send what is due. Returns the active alerts."""
    try:
        at = now() if at is None else at
        send = send or notify.telegram
        with _lock:
            active = evaluate(settings, db, grace, at)
            st = db.get("alerts") or {}
            sent = dict(st.get("sent") or {})
            if telegram_configured(settings):
                title = settings.app_config.get("app_title", "A!")
                for a in active:
                    if due(sent, a["kind"], at):
                        send(settings, f"⚠️ {title}: {a['text']}\n{settings.base_url}/admin")
                        sent[a["kind"]] = at
            db.put("alerts", {"active": active, "sent": sent, "checked": at})
            return active
    except Exception:
        log.exception("alert check failed")
        return []
