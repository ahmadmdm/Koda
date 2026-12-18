"""The build job: register approved devices -> certificate -> Ad Hoc profiles -> re-sign -> publish.

One job at a time. Requests that arrive while a job runs set a flag, and the worker runs exactly one
more job afterwards (coalescing). A failed job never replaces the last good build.
"""
from __future__ import annotations

import datetime as dt
import logging
import os
import secrets
import shutil
import threading
import time
import traceback
from pathlib import Path

from cryptography import x509
from cryptography.hazmat.primitives.serialization import Encoding

from . import access, certs, entitlements as ents, ipa, lumen, signer
from .asc import ASCError
from .db import DB, now
from .udid import canon

log = logging.getLogger("ota.pipeline")
KEEP_BUILDS = 2


class JobError(RuntimeError):
    pass


class Pipeline:
    def __init__(self, settings, db: DB, asc_factory):
        self.s = settings
        self.db = db
        self.asc_factory = asc_factory
        self.lock = threading.Lock()
        self.running = False
        self.dirty = False
        self.thread: threading.Thread | None = None
        self._log: list[str] = []
        self.renew_profiles = False  # set by maintenance: make new profiles even if the stored ones look fine
        self.on_failure = None  # called after a failed job (alerts.check), errors swallowed

    # --- scheduling ---------------------------------------------------------------------------
    def request_renewal(self, reason: str = "") -> None:
        """A job that must create new profiles (expiring/invalid in App Store Connect)."""
        with self.lock:
            self.renew_profiles = True
        self.request(reason)

    def request(self, reason: str = "") -> None:
        with self.lock:
            self.dirty = True
            if reason:
                log.info("job requested: %s", reason)
            if self.running:
                return
            self.running = True
            self.thread = threading.Thread(target=self._worker, name="ota-job", daemon=True)
            self.thread.start()

    def _worker(self) -> None:
        while True:
            with self.lock:
                if not self.dirty:
                    self.running = False
                    return
                self.dirty = False
            try:
                self.run_once()
            except Exception:  # run_once records its own errors; this is a last resort
                log.exception("job crashed")

    def wait(self, timeout: float = 600) -> None:
        """Tests/CLI: wait until no job is running or queued."""
        end = time.time() + timeout
        while time.time() < end:
            with self.lock:
                if not self.running and not self.dirty:
                    return
            time.sleep(0.05)
        raise TimeoutError("job did not finish")

    @property
    def busy(self) -> bool:
        return self.running

    def _note(self, msg: str) -> None:
        log.info(msg)
        self._log.append(f"{time.strftime('%H:%M:%S')} {msg}")
        self.db.put("job", {**(self.db.get("job") or {}), "log": self._log[-60:]})

    # --- the job ------------------------------------------------------------------------------
    def run_once(self) -> bool:
        self._log = []
        started = now()
        self.db.put("job", {"state": "running", "started": started, "log": []})
        try:
            result = self._run()
            self.db.put("job", {"state": "ok", "started": started, "finished": now(), "log": self._log[-60:],
                                "summary": result})
            return True
        except Exception as e:
            msg = str(e) if isinstance(e, (ASCError, JobError, signer.SignError, ipa.IPAError, ValueError)) \
                else f"{type(e).__name__}: {e}"
            log.error("job failed: %s\n%s", msg, traceback.format_exc())
            self._note(f"FAILED: {msg}")
            self.db.put("job", {"state": "failed", "started": started, "finished": now(), "error": msg,
                                "log": self._log[-60:]})
            if self.on_failure:
                try:
                    self.on_failure()
                except Exception:
                    log.exception("job on_failure failed")
            return False

    def _run(self) -> str:
        s, db = self.s, self.db
        base = s.data_dir / "uploads" / "base.ipa"
        if not base.exists():
            raise JobError("No base IPA uploaded yet (admin page > upload, or scripts/upload-ipa.sh).")
        asc = self.asc_factory()

        # 1. register approved devices
        for d in db.q("SELECT * FROM devices WHERE state='approved'"):
            name = (d["name"] or "iPhone")[:40]
            try:
                res = asc.register_device(f"A! {name}", d["udid"])
                db.x("UPDATE devices SET state='registered', asc_id=?, error=NULL, updated_at=? WHERE udid=?",
                     (res["id"], now(), d["udid"]))
                self._note(f"registered device {name}")
            except ASCError as e:
                db.x("UPDATE devices SET state='error', error=?, updated_at=? WHERE udid=?", (str(e), now(), d["udid"]))
                db.x("UPDATE requests SET status='failed', error=?, updated_at=? WHERE udid=? AND status='approved'",
                     (str(e), now(), d["udid"]))
                self._note(f"could not register {name}: {e}")
                if e.status in (401, 403, 0):
                    raise

        # 2. certificate
        ident = certs.ensure(asc, s.data_dir / "signing", self._note)
        cert_der = x509.load_pem_x509_certificate(ident.cert_path.read_bytes()).public_bytes(Encoding.DER)

        # 3. devices for the profiles
        enabled = asc.enabled_ios_devices()
        udids = sorted({canon(d["attributes"]["udid"]) for d in enabled})
        self._note(f"{len(udids)} enabled iPhone/iPad devices in the account")
        try:
            db.put("device_counts", {"counts": asc.device_counts(), "at": now()})
        except ASCError as e:
            self._note(f"could not refresh device counts: {e}")

        # 4. unpack the base IPA, find the bundles that need profiles
        work = s.data_dir / "work" / f"job-{int(time.time())}"
        shutil.rmtree(work, ignore_errors=True)
        try:
            ipa.extract(base, work / "root")
            app = ipa.main_app(work / "root")
            bundles = ipa.provisioned_bundles(app)
            bundle_ids = [b.bundle_id for b in bundles]
            declared = {b["bundle_id"]: b["declared_entitlements"] for b in s.app_config["bundles"]}
            unknown = [b for b in bundle_ids if b not in declared]
            if unknown:
                raise JobError(f"The IPA contains bundles not in app_config.json: {unknown}. "
                               "Run scripts/sync_project_config.py and redeploy.")

            companion = None
            source = s.data_dir / "uploads" / "Lumen.ipa"
            if source.is_file():
                companion = lumen.prepare(source, work / "lumen")
                bundle_ids.append(companion.bundle_id)
                declared[companion.bundle_id] = {}
            signing_targets = bundles + ([companion] if companion else [])

            # 5. profiles: reuse the current ones if nothing changed, else make new ones
            profiles, created = self._profiles(asc, ident, enabled, udids, bundle_ids)

            # 6. the update key goes into the app before signing, so the app's signature seals it
            key = s.app_key()
            key_file = app / access.BUNDLE_KEY_FILE
            if key_file.is_symlink() or key_file.exists():
                key_file.unlink()  # never write through a link that came with the base IPA
            key_file.write_text(key)
            os.chmod(key_file, 0o644)

            # 7. entitlements + sign + verify
            warnings: list[str] = []
            team = s.app_config["team_id"]
            entitlement_map, profile_bytes = {}, {}
            for b in signing_targets:
                data = (s.data_dir / "profiles" / profiles[b.bundle_id]["file"]).read_bytes()
                p = ents.parse_profile(data)
                if cert_der not in p.get("DeveloperCertificates", []):
                    raise JobError(f"profile for {b.bundle_id} does not contain the server's certificate")
                e, w = ents.derive(p["Entitlements"], declared[b.bundle_id], team, b.bundle_id)
                entitlement_map[b.bundle_id], profile_bytes[b.bundle_id] = e, data
                warnings += w
            for w in warnings:
                self._note("warning: " + w)
            signer.sign_bundles(bundles, profile_bytes, entitlement_map, ident.key_path, ident.cert_path,
                                work / "ent", s.rcodesign, team, ident.chain_path)
            if companion:
                signer.sign_bundles([companion], profile_bytes, entitlement_map, ident.key_path, ident.cert_path,
                                    work / "lumen-ent", s.rcodesign, team, ident.chain_path)
            problems = []
            for b in signing_targets:
                sealed = {access.BUNDLE_KEY_FILE: key.encode()} if b.path == app else None
                problems += signer.verify_bundle(b.path, entitlement_map[b.bundle_id], profile_bytes[b.bundle_id],
                                                 sealed=sealed)
            if problems:
                raise JobError("signature check failed: " + "; ".join(problems))
            self._note(f"signed {len(bundles)} bundles: " + ", ".join(b.rel or b.path.name for b in bundles))

            # 8. publish
            build_id = secrets.token_urlsafe(12)
            out = s.data_dir / "builds" / build_id
            out.mkdir(parents=True)
            ipa.pack(work / "root", out / "A.ipa")
            info = bundles[-1].info
            build = {
                "id": build_id, "created": now(), "bundle_id": info["CFBundleIdentifier"],
                "version": str(info.get("CFBundleShortVersionString", "1.0")),
                "build": str(info.get("CFBundleVersion", "")), "min_os": str(info.get("MinimumOSVersion", "")),
                "udids": udids, "profiles": {k: {kk: v[kk] for kk in ("id", "name", "expires")}
                                             for k, v in profiles.items()},
                "size": (out / "A.ipa").stat().st_size, "warnings": warnings, "cert_id": ident.cert_id,
                "notes": str((db.get("base_ipa") or {}).get("notes") or ""),
                "ota_key": True,  # OTAKey.txt is inside (the key itself is never stored with the build)
            }
            if companion:
                ipa.pack(work / "lumen", out / "Lumen.ipa")
                build["lumen"] = {"bundle_id": companion.bundle_id,
                                  "version": str(companion.info["CFBundleShortVersionString"]),
                                  "build": str(companion.info["CFBundleVersion"]),
                                  "min_os": str(companion.info.get("MinimumOSVersion", ""))}
                self._note("verified Lumen for the same devices")
            previous = db.get("current_build")
            if previous:
                db.put("previous_build", {k: previous.get(k) for k in ("id", "version", "build", "created",
                                                                         "bundle_id", "lumen")})
            db.put("current_build", build)
            self._note(f"published build {build['version']} ({build['build']}) for {len(udids)} devices")
        finally:
            shutil.rmtree(work, ignore_errors=True)

        # 9. only now that the new build works: delete our older profiles in the account
        if created:
            keep = {p["id"] for p in profiles.values()}
            try:
                for old in asc.list_profiles(s.profile_name_prefix + " "):
                    if old["id"] not in keep:
                        asc.delete_profile(old["id"])
                        self._note(f"deleted old profile {old['attributes'].get('name')}")
            except ASCError as e:
                self._note(f"warning: could not delete old profiles: {e}")
            for f in (s.data_dir / "profiles").glob("*.mobileprovision"):
                if f.name not in {p["file"] for p in profiles.values()}:
                    f.unlink()
        self._prune_builds(build_id)

        # 10. requests whose device is in this build are ready
        ready = 0
        in_build = set(udids)
        for r in db.q("SELECT id, udid FROM requests WHERE status IN ('approved','failed') AND udid IS NOT NULL"):
            if canon(r["udid"]) in in_build:
                db.x("UPDATE requests SET status='ready', error=NULL, updated_at=? WHERE id=?", (now(), r["id"]))
                ready += 1
        return f"build {build['version']} for {len(udids)} devices; {ready} request(s) ready"

    def _profiles(self, asc, ident, enabled, udids, bundle_ids) -> tuple[dict, bool]:
        s, db = self.s, self.db
        current = db.get("profiles") or {}
        soon = (dt.datetime.now(dt.timezone.utc) + dt.timedelta(days=30)).isoformat()
        reusable = all(
            b in current and current[b]["cert_id"] == ident.cert_id
            and sorted({canon(u) for u in current[b]["udids"]}) == udids
            and (s.data_dir / "profiles" / current[b]["file"]).exists() and current[b].get("expires", "") > soon
            for b in bundle_ids) and not self.renew_profiles
        if reusable:
            self._note("profiles unchanged; reusing them")
            return {b: current[b] for b in bundle_ids}, False
        stamp = time.strftime("%Y%m%d-%H%M%S")
        device_ids = [d["id"] for d in enabled]
        new = {}
        for b in bundle_ids:
            res = asc.find_bundle_id(b)
            name = f"{s.profile_name_prefix} {b} {stamp}"
            prof = asc.create_adhoc_profile(name, res["id"], ident.cert_id, device_ids)
            fname = f"{prof.id}.mobileprovision"
            (s.data_dir / "profiles" / fname).write_bytes(prof.content)
            parsed = ents.parse_profile(prof.content)
            expires = parsed["ExpirationDate"]
            if isinstance(expires, dt.datetime):
                expires = expires.replace(tzinfo=dt.timezone.utc).isoformat()
            new[b] = {"id": prof.id, "name": name, "file": fname, "cert_id": ident.cert_id,
                      "udids": udids, "expires": expires}
            self._note(f"created profile {name}")
        db.put("profiles", new)
        self.renew_profiles = False
        return new, True

    def _prune_builds(self, current_id: str) -> None:
        builds = sorted((p for p in (self.s.data_dir / "builds").iterdir() if p.is_dir()),
                        key=lambda p: p.stat().st_mtime, reverse=True)
        for old in builds[KEEP_BUILDS:]:
            if old.name != current_id:
                shutil.rmtree(old, ignore_errors=True)


def approve_device(db: DB, udid: str, name: str, product: str) -> None:
    """Mark a device approved (registered with Apple by the next job) unless it is already registered."""
    udid = canon(udid)
    existing = db.one("SELECT state FROM devices WHERE udid=?", (udid,))
    if existing and existing["state"] == "registered":
        return
    db.x("INSERT INTO devices(udid,name,product,state,created_at,updated_at) VALUES(?,?,?,'approved',?,?) "
         "ON CONFLICT(udid) DO UPDATE SET state='approved', error=NULL, name=excluded.name, "
         "product=excluded.product, updated_at=excluded.updated_at", (udid, name, product, now(), now()))


def clean_work(data_dir: Path) -> None:
    """Leftovers of a job interrupted by a restart."""
    shutil.rmtree(data_dir / "work", ignore_errors=True)
    (data_dir / "work").mkdir(parents=True, exist_ok=True)
