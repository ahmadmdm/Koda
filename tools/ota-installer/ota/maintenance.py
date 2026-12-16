"""Background maintenance, run inside the app process every 6 hours (and once shortly after start).

1. Renewal: if the server's distribution certificate expires within 14 days or is revoked, or a current Ad Hoc
   profile expires within 14 days or is missing/invalid in App Store Connect -> rebuild with new profiles
   (the normal pipeline job; certs.ensure() replaces the certificate itself).
2. Device sync: the enabled iPhone/iPad list in App Store Connect is the truth. Devices removed or disabled
   there are marked "removed" locally and drop out of the next build; a changed list triggers a rebuild.
3. Daily SQLite backup (sqlite3 backup API) into <data>/backups/, newest 14 kept.
4. Old build folders are deleted except the current and the previous one.
5. Requests that never got past the enrolment profile are deleted once their link has expired (with their
   one-time tokens); kv "request_audit" keeps how many were deleted.

Never two runs at once (non-blocking lock); every error is logged and recorded, never raised to the loop.
The result is stored in kv "maintenance" and shown on /admin.
"""
from __future__ import annotations

import datetime as dt
import logging
import shutil
import sqlite3
import threading
import time
import traceback
from pathlib import Path

from . import certs
from .asc import ASCError
from .db import DB, ENROLL_TTL, now
from .udid import canon

log = logging.getLogger("ota.maintenance")

INTERVAL = 6 * 3600
FIRST_DELAY = 60            # let the server finish starting before talking to Apple
RENEW_WITHIN = dt.timedelta(days=14)
BACKUP_EVERY = 24 * 3600 - 15 * 60   # "daily", tolerant of the 6-hour cadence drifting a little
BACKUPS_KEPT = 14
SYNC_REJECTED = "device disabled or removed in App Store Connect"  # requests.error set by the device sync
PURGE_AFTER = ENROLL_TTL + 3600      # never-enrolled requests: their enrolment link died at ENROLL_TTL


def _parse_time(v) -> dt.datetime | None:
    if isinstance(v, dt.datetime):
        return v if v.tzinfo else v.replace(tzinfo=dt.timezone.utc)
    if not v:
        return None
    try:
        t = dt.datetime.fromisoformat(str(v).replace("Z", "+00:00"))
    except ValueError:
        return None
    return t if t.tzinfo else t.replace(tzinfo=dt.timezone.utc)


# --- pure decisions (unit-tested) -------------------------------------------------------------------
def certificate_reasons(cert_expires: dt.datetime | None, cert_in_asc: bool, at: dt.datetime) -> list[str]:
    if cert_expires is None:
        return ["no distribution certificate stored"]
    if not cert_in_asc:
        return ["distribution certificate is revoked or missing in App Store Connect"]
    if cert_expires - at <= RENEW_WITHIN:
        return [f"distribution certificate expires {cert_expires:%Y-%m-%d}"]
    return []


def profile_reasons(current: dict, asc_profiles: list[dict], at: dt.datetime) -> list[str]:
    """`current`: the build's profiles {bundle_id: {id, name, expires}}; `asc_profiles`: our Ad Hoc profiles
    as listed by App Store Connect (resources with id + attributes)."""
    if not current:
        return ["no current profiles"]
    by_id = {p.get("id"): p.get("attributes", {}) for p in asc_profiles}
    reasons = []
    for bundle, p in sorted(current.items()):
        a = by_id.get(p.get("id"))
        if a is None:
            reasons.append(f"profile for {bundle} is missing in App Store Connect")
            continue
        state = a.get("profileState")
        if state and state != "ACTIVE":
            reasons.append(f"profile for {bundle} is {state}")
            continue
        expires = _parse_time(a.get("expirationDate")) or _parse_time(p.get("expires"))
        if expires is None or expires - at <= RENEW_WITHIN:
            reasons.append(f"profile for {bundle} expires {expires:%Y-%m-%d}" if expires
                           else f"profile for {bundle} has no expiry date")
    return reasons


def device_changes(build_udids: list[str], enabled_udids: list[str]) -> tuple[set[str], set[str]]:
    """(added, dropped) between the published build and the enabled devices in App Store Connect."""
    have = {u.lower() for u in build_udids}
    want = {u.lower() for u in enabled_udids}
    return want - have, have - want


def builds_to_delete(build_dirs: list[Path], keep_ids: set[str]) -> list[Path]:
    """Everything except the current and previous build; if the previous id is unknown, the newest other one."""
    keep = {k for k in keep_ids if k}
    others = sorted((d for d in build_dirs if d.name not in keep), key=lambda d: d.stat().st_mtime, reverse=True)
    if len(keep) < 2 and others:
        others = others[1:]
    return others


def backup_due(last: float | None, at: float) -> bool:
    return not last or at - last >= BACKUP_EVERY


def purge_never_enrolled(db: DB, at: float) -> int:
    """Delete requests whose enrolment link expired before any device answered (no UDID). The status page of
    such a request said "expired" anyway; the row only kept two live-looking tokens around."""
    with db.tx():
        n = db.x("DELETE FROM requests WHERE status='awaiting_profile' AND udid IS NULL AND created_at<?",
                 (at - PURGE_AFTER,))
        if n:
            audit = db.get("request_audit") or {}
            db.put("request_audit", {**audit, "never_enrolled_deleted": int(audit.get("never_enrolled_deleted", 0)) + n,
                                     "last_deleted_at": at})
    return n


# --- runner -----------------------------------------------------------------------------------------
class Maintenance:
    def __init__(self, settings, db: DB, pipeline, interval: float = INTERVAL):
        self.s = settings
        self.db = db
        self.pipeline = pipeline
        self.interval = interval
        self._run_lock = threading.Lock()
        self._stop = threading.Event()
        self.thread: threading.Thread | None = None
        self.after_run = None  # called after every pass (alerts.check), errors swallowed

    @property
    def busy(self) -> bool:
        return self._run_lock.locked()

    # loop
    def start(self, first_delay: float = FIRST_DELAY) -> None:
        if self.thread and self.thread.is_alive():
            return
        self._stop.clear()
        self.thread = threading.Thread(target=self._loop, args=(first_delay,), name="ota-maintenance", daemon=True)
        self.thread.start()

    def stop(self) -> None:
        self._stop.set()

    def _loop(self, first_delay: float) -> None:
        if self._stop.wait(first_delay):
            return
        while not self._stop.is_set():
            try:
                self.run_once()
            except Exception:  # run_once records its own errors; last resort
                log.exception("maintenance crashed")
            if self._stop.wait(self.interval):
                return

    # one pass
    def run_once(self) -> dict | None:
        """Returns the recorded result, or None if another run is in progress."""
        if not self._run_lock.acquire(blocking=False):
            log.info("maintenance already running; skipped")
            return None
        try:
            return self._run_locked()
        finally:
            self._run_lock.release()

    def _run_locked(self) -> dict:
        started = now()
        prev = self.db.get("maintenance") or {}
        self.db.put("maintenance", {**prev, "state": "running", "started": started})
        actions: list[str] = []
        errors: list[str] = []
        last_backup = prev.get("last_backup")

        def backup_step(acts: list[str]) -> None:
            nonlocal last_backup
            if backup_due(last_backup, started):
                acts.append(self._backup())
                last_backup = started

        for name, step in (("renewal + device sync", self._apple_steps), ("backup", backup_step),
                           ("cleanup", self._cleanup), ("expired requests", self._purge_requests)):
            try:
                step(actions)
            except Exception as e:
                msg = str(e) if isinstance(e, ASCError) else f"{type(e).__name__}: {e}"
                log.error("maintenance %s failed: %s\n%s", name, msg, traceback.format_exc())
                errors.append(f"{name}: {msg}")

        streak = int(prev.get("failed_streak") or 0) + 1 if errors else 0
        result = {"state": "failed" if errors else "ok", "started": started, "finished": now(),
                  "actions": actions or ["nothing to do"], "errors": errors, "last_backup": last_backup,
                  "failed_streak": streak}
        self.db.put("maintenance", result)
        (log.warning if errors else log.info)("maintenance done: %s%s", "; ".join(result["actions"]),
                                              (" | errors: " + "; ".join(errors)) if errors else "")
        if self.after_run:
            try:
                self.after_run()
            except Exception:
                log.exception("maintenance after_run failed")
        return result

    def _apple_steps(self, actions: list[str]) -> None:
        build = self.db.get("current_build")
        base = self.s.data_dir / "uploads" / "base.ipa"
        if not build or not base.exists():
            actions.append("no published build; renewal and device sync skipped")
            return
        asc = self.pipeline.asc_factory()
        at = dt.datetime.now(dt.timezone.utc)

        # 1. renewal
        ident = certs.load(self.s.data_dir / "signing")
        cert_in_asc = bool(ident) and asc.get_certificate(ident.cert_id) is not None
        reasons = certificate_reasons(ident.expires if ident else None, cert_in_asc, at)
        current = build.get("profiles") or {}
        asc_profiles = asc.list_profiles(self.s.profile_name_prefix + " ")
        reasons += profile_reasons(current, asc_profiles, at)

        # 2. device sync
        listed_at = now()
        enabled = asc.enabled_ios_devices()
        enabled_udids = [d["attributes"]["udid"] for d in enabled]
        if not enabled_udids:
            # never wipe every device because of one odd answer; a build needs at least one device anyway
            raise ASCError(0, "App Store Connect returned no enabled iPhone/iPad devices; device sync skipped")
        dropped_local = self._sync_devices({canon(u) for u in enabled_udids}, listed_at,
                                           {canon(u) for u in build.get("udids") or []})
        if dropped_local:
            actions.append(f"marked {dropped_local} device(s) removed (disabled or deleted in App Store Connect)")
        added, dropped = device_changes(build.get("udids") or [], enabled_udids)
        try:
            self.db.put("device_counts", {"counts": asc.device_counts(), "at": now()})
        except ASCError as e:
            log.warning("could not refresh device counts: %s", e)

        if reasons:
            actions.append("renewal: " + "; ".join(reasons) + " -> rebuild with new profiles")
            self.pipeline.request_renewal("maintenance renewal")
        elif added or dropped:
            actions.append(f"device list changed (+{len(added)} / -{len(dropped)}) -> rebuild")
            self.pipeline.request("maintenance device sync")
        else:
            actions.append("certificate, profiles and devices are current")

    def _sync_devices(self, enabled: set[str], listed_at: float | None = None,
                      in_build: set[str] = frozenset()) -> int:
        """`enabled`, `in_build`: canonical UDIDs. `listed_at`: when the enabled list was requested. A build job
        runs concurrently with this; a device it registered after that moment is legitimately missing from the
        list and must not be marked removed (that used to reject the friend's request for good)."""
        changed = 0
        for d in self.db.q("SELECT udid, updated_at FROM devices WHERE state='registered'"):
            if canon(d["udid"]) not in enabled:
                if listed_at is not None and d["updated_at"] >= listed_at:
                    continue  # registered while the list was being fetched; the next run decides
                if self.db.x("UPDATE devices SET state='removed', error=?, updated_at=? "
                             "WHERE udid=? AND state='registered'",
                             ("disabled or removed in App Store Connect", now(), d["udid"])) != 1:
                    continue
                self.db.x("UPDATE requests SET status='rejected', error=?, updated_at=? "
                          "WHERE udid=? AND status IN ('ready','approved')",
                          (SYNC_REJECTED, now(), d["udid"]))
                changed += 1
        for d in self.db.q("SELECT udid FROM devices WHERE state='removed'"):
            if canon(d["udid"]) in enabled:  # re-enabled there by the owner
                self.db.x("UPDATE devices SET state='registered', error=NULL, updated_at=? WHERE udid=?",
                          (now(), d["udid"]))
                # the requests this sync rejected come back too (they stayed "rejected" forever): ready if the
                # published build already has the device, else approved until the rebuild that follows
                self.db.x("UPDATE requests SET status=?, error=NULL, updated_at=? "
                          "WHERE udid=? AND status='rejected' AND error=?",
                          ("ready" if canon(d["udid"]) in in_build else "approved", now(), d["udid"],
                           SYNC_REJECTED))
        return changed

    def _backup(self) -> str:
        folder = self.s.data_dir / "backups"
        folder.mkdir(parents=True, exist_ok=True)
        name = f"ota-{time.strftime('%Y%m%d-%H%M%S', time.gmtime())}.sqlite3"
        tmp = folder / (name + ".part")
        dst = sqlite3.connect(tmp)
        try:
            with self.db.lock:
                self.db.conn.backup(dst)
        finally:
            dst.close()
        tmp.rename(folder / name)
        old = sorted(folder.glob("ota-*.sqlite3"), reverse=True)[BACKUPS_KEPT:]
        for f in old:
            f.unlink(missing_ok=True)
        for f in folder.glob("*.part"):
            if f.name != tmp.name:
                f.unlink(missing_ok=True)
        return f"backup {name}" + (f" (deleted {len(old)} old)" if old else "")

    def _cleanup(self, actions: list[str]) -> None:
        if self.pipeline.busy:  # a job may be writing a new build folder right now
            return
        root = self.s.data_dir / "builds"
        keep = {(self.db.get("current_build") or {}).get("id"), (self.db.get("previous_build") or {}).get("id")}
        if not (self.db.get("current_build") or {}).get("id"):
            return
        gone = builds_to_delete([p for p in root.iterdir() if p.is_dir()], keep)
        for d in gone:
            shutil.rmtree(d, ignore_errors=True)
        if gone:
            actions.append(f"deleted {len(gone)} old build folder(s)")

    def _purge_requests(self, actions: list[str]) -> None:
        n = purge_never_enrolled(self.db, now())
        if n:
            actions.append(f"deleted {n} expired request(s) that never enrolled a device")
