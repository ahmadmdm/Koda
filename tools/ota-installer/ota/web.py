"""FastAPI app: public pages (Arabic, RTL), enrollment, downloads, and the owner's /admin."""
from __future__ import annotations

import logging
import os
import plistlib
import secrets
import threading
import time
import zipfile
from contextlib import asynccontextmanager
from datetime import datetime, timezone
from pathlib import Path
from urllib.parse import unquote

from fastapi import FastAPI, Form, HTTPException, Request, UploadFile
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse, RedirectResponse, Response
from fastapi.staticfiles import StaticFiles
from fastapi.templating import Jinja2Templates

from . import auth, invites, manifest, mobileconfig, notify
from .asc import ASCError, load_client
from .config import PACKAGE_DIR, Settings
from .db import DB, now
from .maintenance import Maintenance
from .pipeline import Pipeline, approve_device, clean_work

log = logging.getLogger("ota.web")
ENROLL_TTL = 24 * 3600
MAX_IPA = 2 * 1024 ** 3
MAX_NOTES = 2000

STATUS_TEXT = {
    "awaiting_profile": "ثبّت ملف التسجيل",
    "pending": "بانتظار موافقة صاحب التطبيق",
    "approved": "جارٍ تجهيز نسختك",
    "ready": "جاهز للتثبيت",
    "rejected": "لم تتم الموافقة على الطلب",
    "failed": "تعذّر تجهيز جهازك",
    "expired": "انتهت صلاحية الطلب",
}


def create_app(settings: Settings | None = None, asc_factory=None) -> FastAPI:
    s = settings or Settings.from_env()
    s.ensure_dirs()
    clean_work(s.data_dir)
    db = DB(s.data_dir / "ota.sqlite3")
    pipeline = Pipeline(s, db, asc_factory or (lambda: load_client(s)))
    maintenance = Maintenance(s, db, pipeline)
    secret = s.session_secret()
    login_ip = auth.RateLimiter(5, 15 * 60)
    login_global = auth.RateLimiter(30, 15 * 60)
    request_ip = auth.RateLimiter(10, 3600)
    enroll_ip = auth.RateLimiter(30, 3600)

    @asynccontextmanager
    async def lifespan(_app):
        if s.maintenance:
            maintenance.start()
        try:
            yield
        finally:
            maintenance.stop()

    app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None, lifespan=lifespan)
    app.state.settings, app.state.db, app.state.pipeline = s, db, pipeline
    app.state.maintenance = maintenance
    templates = Jinja2Templates(directory=str(PACKAGE_DIR / "templates"))
    templates.env.filters["utc"] = lambda ts: datetime.fromtimestamp(ts, timezone.utc).strftime("%Y-%m-%d %H:%M UTC")
    app.mount("/static", StaticFiles(directory=str(PACKAGE_DIR / "static")), name="static")
    title = s.app_config.get("app_title", "A!")

    @app.middleware("http")
    async def headers(request: Request, call_next):
        resp = await call_next(request)
        resp.headers.setdefault("X-Content-Type-Options", "nosniff")
        resp.headers.setdefault("Referrer-Policy", "no-referrer")
        resp.headers.setdefault("X-Frame-Options", "DENY")
        resp.headers.setdefault("Content-Security-Policy",
                                "default-src 'self'; img-src 'self' data:; style-src 'self'; script-src 'self'; "
                                "form-action 'self'; frame-ancestors 'none'; base-uri 'none'")
        if request.url.path.startswith(("/admin", "/r/", "/i/", "/api/")):
            resp.headers.setdefault("Cache-Control", "no-store")
        return resp

    def ip(request: Request) -> str:
        # Behind Cloudflare -> host Caddy (loopback) -> this container (bound to 127.0.0.1 only),
        # CF-Connecting-IP is the visitor's address. Only trusted when OTA_TRUST_CF_CONNECTING_IP=1.
        if s.trust_cf_ip:
            cf = request.headers.get("cf-connecting-ip", "").strip()
            if cf and len(cf) <= 45:
                return cf
        return request.client.host if request.client else "?"

    def render(request: Request, name: str, http_status: int = 200, **ctx) -> HTMLResponse:
        build = db.get("current_build")
        return templates.TemplateResponse(request, name, {"title": title, "build": build, **ctx},
                                          status_code=http_status)

    def get_request(rid: str):
        r = db.one("SELECT * FROM requests WHERE id=?", (rid,))
        if not r:
            raise HTTPException(404)
        return r

    def effective_status(r) -> str:
        if r["status"] == "awaiting_profile" and now() - r["created_at"] > ENROLL_TTL:
            return "expired"
        if r["status"] == "ready":
            build = db.get("current_build")
            if not build or r["udid"] not in build["udids"]:
                return "approved"  # e.g. a rebuild dropped the device; next job brings it back
        return r["status"]

    # --- public pages ------------------------------------------------------------------------------
    @app.get("/", response_class=HTMLResponse)
    def landing(request: Request, code: str = ""):
        return render(request, "landing.html", code=invites.normalize(code))

    @app.post("/request")
    def new_request(request: Request, name: str = Form(""), code: str = Form("")):
        if request_ip.blocked(ip(request)):
            return render(request, "landing.html", http_status=429, code=invites.normalize(code),
                          error="طلبات كثيرة من هذه الشبكة. حاول لاحقًا.")
        request_ip.hit(ip(request))
        code = invites.normalize(code)
        if code and not invites.is_valid(db, code):
            return render(request, "landing.html", http_status=400, code=code,
                          error="رمز الدعوة غير صحيح أو مستخدم بالكامل. اتركه فارغًا لترسل طلبًا ينتظر الموافقة.")
        rid, token = secrets.token_urlsafe(18), secrets.token_urlsafe(24)
        db.x("INSERT INTO requests(id,enroll_token,created_at,updated_at,note,invite_code,status,ip) "
             "VALUES(?,?,?,?,?,?, 'awaiting_profile', ?)",
             (rid, token, now(), now(), name.strip()[:60], code or None, ip(request)))
        return RedirectResponse(f"/r/{rid}", status_code=303)

    @app.get("/r/{rid}", response_class=HTMLResponse)
    def status_page(request: Request, rid: str):
        r = get_request(rid)
        st = effective_status(r)
        return render(request, "status.html", r=r, status=st, status_text=STATUS_TEXT[st],
                      job=db.get("job") or {})

    @app.get("/api/r/{rid}")
    def status_api(rid: str):
        r = get_request(rid)
        st = effective_status(r)
        job = db.get("job") or {}
        return {"status": st, "text": STATUS_TEXT[st], "job_failed": job.get("state") == "failed",
                "install": f"/i/{rid}" if st == "ready" else None}

    @app.get("/r/{rid}/enroll.mobileconfig")
    def enrollment_profile(rid: str):
        r = get_request(rid)
        if effective_status(r) != "awaiting_profile" or r["enroll_used"]:
            raise HTTPException(410, "used or expired")
        body, _signed = mobileconfig.maybe_sign(mobileconfig.build(s.base_url, r["enroll_token"], title=title),
                                                s.tls_cert_path, s.tls_key_path)
        return Response(body, media_type="application/x-apple-aspen-config",
                        headers={"Content-Disposition": 'attachment; filename="A-enroll.mobileconfig"'})

    @app.post("/enroll")
    async def enroll(request: Request, token: str = ""):
        if enroll_ip.blocked(ip(request)):
            raise HTTPException(429)
        enroll_ip.hit(ip(request))
        body = await request.body()
        if not token or len(body) > 256 * 1024:
            raise HTTPException(400)
        r = db.one("SELECT * FROM requests WHERE enroll_token=?", (token,))
        if not r or r["enroll_used"] or now() - r["created_at"] > ENROLL_TTL:
            raise HTTPException(403, "invalid or used token")
        try:
            dev = mobileconfig.parse_device_response(body)
        except ValueError as e:
            raise HTTPException(400, str(e))
        if dev["challenge"] and dev["challenge"] != token:
            raise HTTPException(403, "challenge mismatch")
        # one-time: mark used first, atomically
        if db.x("UPDATE requests SET enroll_used=1 WHERE id=? AND enroll_used=0", (r["id"],)) != 1:
            raise HTTPException(403, "invalid or used token")
        udid = dev["udid"]
        name = dev["device_name"] or r["note"] or "iPhone"
        build = db.get("current_build")
        known = db.one("SELECT state FROM devices WHERE udid=?", (udid,))
        if build and udid in build["udids"]:
            status = "ready"
        elif known and known["state"] in ("registered", "approved"):
            status = "approved"
        elif invites.consume(db, r["invite_code"]):
            status = "approved"
        else:
            status = "pending"
        db.x("UPDATE requests SET udid=?, product=?, os_version=?, device_name=?, status=?, updated_at=? WHERE id=?",
             (udid, dev["product"], dev["version"], name, status, now(), r["id"]))
        who = f"{name} ({dev['product']}, iOS build {dev['version']})" + (f" / {r['note']}" if r["note"] else "")
        if status == "approved":
            approve_device(db, udid, name, dev["product"])
            pipeline.request(f"device {name}")
            notify.telegram(s, f"{title}: جهاز جديد قُبل تلقائيًا: {who}")
        elif status == "pending":
            notify.telegram(s, f"{title}: طلب جديد ينتظر موافقتك: {who}\n{s.base_url}/admin")
        return RedirectResponse(f"/r/{r['id']}", status_code=301)

    @app.get("/i/{rid}", response_class=HTMLResponse)
    def install_page(request: Request, rid: str):
        r = get_request(rid)
        build = db.get("current_build")
        if effective_status(r) != "ready" or not build:
            return RedirectResponse(f"/r/{rid}", status_code=303)
        url = manifest.itms_url(f"{s.base_url}/b/{build['id']}/manifest.plist")
        return render(request, "install.html", r=r, itms=url)

    def build_dir(build_id: str) -> Path:
        d = (s.data_dir / "builds" / build_id)
        if "/" in build_id or ".." in build_id or not (d / "A.ipa").exists():
            raise HTTPException(404)
        return d

    @app.api_route("/b/{build_id}/manifest.plist", methods=["GET", "HEAD"])
    def manifest_plist(build_id: str):
        build_dir(build_id)
        build = db.get("current_build") or {}
        body = manifest.build(f"{s.base_url}/b/{build_id}/A.ipa", build.get("bundle_id", s.app_config["main_bundle_id"]),
                              build.get("version", "1.0"), title, f"{s.base_url}/static/icon-57.png",
                              f"{s.base_url}/static/icon-512.png")
        return Response(body, media_type="text/xml")

    @app.api_route("/b/{build_id}/A.ipa", methods=["GET", "HEAD"])
    def ipa_file(build_id: str):
        return FileResponse(build_dir(build_id) / "A.ipa", media_type="application/octet-stream",
                            filename="A.ipa")

    @app.get("/healthz")
    def health():
        return {"ok": True}

    @app.get("/api/latest")
    def latest():
        """Public: what the app's update check compares against. No secrets, no device data."""
        build = db.get("current_build")
        headers = {"Cache-Control": "no-cache"}
        if not build or not build.get("id"):
            return JSONResponse({"error": "no build"}, status_code=404, headers=headers)
        manifest_url = f"{s.base_url}/b/{build['id']}/manifest.plist"
        published = datetime.fromtimestamp(build.get("created") or 0, timezone.utc)
        return JSONResponse({
            "version": build.get("version", ""),
            "build": build.get("build", ""),
            "manifest_url": manifest_url,
            "itms_url": manifest.itms_url(manifest_url),
            "published_at": published.strftime("%Y-%m-%dT%H:%M:%SZ"),
            "notes": build.get("notes") or None,
        }, headers=headers)

    # --- admin -----------------------------------------------------------------------------------
    def session_of(request: Request) -> str | None:
        tok = request.cookies.get(auth.COOKIE)
        return tok if auth.valid_session(db, tok) else None

    def require_admin(request: Request, csrf: str | None) -> str:
        sess = session_of(request)
        if not sess:
            raise HTTPException(401)
        if not auth.check_csrf(secret, sess, csrf):
            raise HTTPException(403, "bad CSRF token")
        return sess

    def bearer_ok(request: Request) -> bool:
        h = request.headers.get("authorization", "")
        key = "bearer:" + ip(request)
        if login_ip.blocked(key) or login_global.blocked("all"):
            raise HTTPException(429, "too many failed attempts; wait 15 minutes")
        if h.startswith("Bearer ") and auth.check_password(h[7:], s.admin_password):
            return True
        login_ip.hit(key)
        login_global.hit("all")
        raise HTTPException(401)

    @app.get("/admin", response_class=HTMLResponse)
    def admin(request: Request, msg: str = "", err: str = ""):
        sess = session_of(request)
        if not sess:
            return render(request, "admin_login.html")
        reqs = db.q("SELECT * FROM requests WHERE status!='awaiting_profile' OR created_at>? "
                    "ORDER BY created_at DESC LIMIT 200", (now() - ENROLL_TTL,))
        return render(request, "admin.html", csrf=auth.csrf_token(secret, sess), msg=msg, err=err,
                      pending=[r for r in reqs if r["status"] == "pending"], requests=reqs,
                      devices=db.q("SELECT * FROM devices ORDER BY created_at DESC"),
                      invites=invites.all(db), job=db.get("job") or {}, busy=pipeline.busy,
                      counts=db.get("device_counts"), limit=s.device_limit, base_url=s.base_url,
                      base_ipa=_base_info(), asc_ok=s.asc_configured or s.fake_apple, fake=s.fake_apple,
                      profiles=db.get("profiles") or {}, now=now(), maint=db.get("maintenance") or {},
                      maint_busy=maintenance.busy, enabled_maint=s.maintenance)

    def _base_info():
        f = s.data_dir / "uploads" / "base.ipa"
        meta = db.get("base_ipa")
        return {**(meta or {}), "size": f.stat().st_size} if f.exists() else None

    @app.post("/admin/login")
    def admin_login(request: Request, password: str = Form("")):
        key = ip(request)
        if login_ip.blocked(key) or login_global.blocked("all"):
            return render(request, "admin_login.html", http_status=429, error="محاولات كثيرة. انتظر 15 دقيقة.")
        if not auth.check_password(password, s.admin_password):
            login_ip.hit(key)
            login_global.hit("all")
            time.sleep(0.5)
            return render(request, "admin_login.html", http_status=401, error="كلمة المرور غير صحيحة.")
        login_ip.reset(key)
        resp = RedirectResponse("/admin", status_code=303)
        resp.set_cookie(auth.COOKIE, auth.new_session(db), max_age=auth.SESSION_TTL, httponly=True,
                        secure=s.secure_cookies, samesite="strict", path="/")
        return resp

    @app.post("/admin/logout")
    def admin_logout(request: Request, csrf: str = Form("")):
        sess = require_admin(request, csrf)
        auth.end_session(db, sess)
        resp = RedirectResponse("/admin", status_code=303)
        resp.delete_cookie(auth.COOKIE, path="/")
        return resp

    def back(msg: str = "", err: str = "") -> RedirectResponse:
        from urllib.parse import urlencode
        q = urlencode({k: v for k, v in (("msg", msg), ("err", err)) if v})
        return RedirectResponse("/admin" + (f"?{q}" if q else ""), status_code=303)

    @app.post("/admin/requests/{rid}/{action}")
    def admin_request_action(request: Request, rid: str, action: str, csrf: str = Form("")):
        require_admin(request, csrf)
        r = get_request(rid)
        if action == "approve" and r["status"] in ("pending", "rejected", "failed") and r["udid"]:
            db.x("UPDATE requests SET status='approved', error=NULL, updated_at=? WHERE id=?", (now(), rid))
            approve_device(db, r["udid"], r["device_name"] or "iPhone", r["product"] or "")
            pipeline.request("admin approval")
            return back("تمت الموافقة؛ بدأ التجهيز.")
        if action == "reject" and r["status"] in ("pending", "approved", "failed"):
            db.x("UPDATE requests SET status='rejected', updated_at=? WHERE id=?", (now(), rid))
            return back("تم الرفض.")
        return back(err="لا يمكن تنفيذ هذا الإجراء على هذا الطلب.")

    @app.post("/admin/invites")
    def admin_invite(request: Request, csrf: str = Form(""), max_uses: int = Form(1), label: str = Form(""),
                     days: float = Form(0)):
        require_admin(request, csrf)
        try:
            code = invites.create(db, max_uses, label, days or None)
        except ValueError as e:
            return back(err=str(e))
        return back(f"رمز جديد: {code} — الرابط: {s.base_url}/?code={code}")

    @app.post("/admin/invites/{code}/revoke")
    def admin_invite_revoke(request: Request, code: str, csrf: str = Form("")):
        require_admin(request, csrf)
        invites.revoke(db, code)
        return back("تم إلغاء الرمز.")

    @app.post("/admin/rebuild")
    def admin_rebuild(request: Request, csrf: str = Form("")):
        require_admin(request, csrf)
        pipeline.request("admin rebuild")
        return back("بدأ التجهيز.")

    @app.post("/admin/refresh-counts")
    def admin_counts(request: Request, csrf: str = Form("")):
        require_admin(request, csrf)
        try:
            db.put("device_counts", {"counts": pipeline.asc_factory().device_counts(), "at": now()})
        except ASCError as e:
            return back(err=str(e))
        return back("تم تحديث عدد الأجهزة من Apple.")

    def _clean_notes(notes: str) -> str:
        return "".join(ch for ch in (notes or "").strip() if ch == "\n" or ch >= " ")[:MAX_NOTES]

    async def _store_ipa(chunks, notes: str = "") -> str:
        up = s.data_dir / "uploads"
        tmp = up / f"incoming-{secrets.token_hex(4)}.ipa"
        size = 0
        try:
            with open(tmp, "wb") as f:
                async for chunk in chunks:
                    size += len(chunk)
                    if size > MAX_IPA:
                        raise HTTPException(413, "IPA too large")
                    f.write(chunk)
            meta = _inspect_ipa(tmp)
            os.replace(tmp, up / "base.ipa")
        finally:
            tmp.unlink(missing_ok=True)
        db.put("base_ipa", {**meta, "uploaded": now(), "notes": _clean_notes(notes)})
        pipeline.request("new base IPA")
        return f"IPA {meta['version']} ({meta['build']}) uploaded; build started."

    def _inspect_ipa(path: Path) -> dict:
        try:
            with zipfile.ZipFile(path) as z:
                names = [n for n in z.namelist() if n.count("/") == 2 and n.startswith("Payload/")
                         and n.endswith(".app/Info.plist")]
                if len(names) != 1:
                    raise ValueError("no Payload/*.app/Info.plist")
                info = plistlib.loads(z.read(names[0]))
        except (zipfile.BadZipFile, ValueError) as e:
            raise HTTPException(400, f"not a valid IPA: {e}")
        if info.get("CFBundleIdentifier") != s.app_config["main_bundle_id"]:
            raise HTTPException(400, f"IPA is {info.get('CFBundleIdentifier')}, expected {s.app_config['main_bundle_id']}")
        return {"version": str(info.get("CFBundleShortVersionString", "")), "build": str(info.get("CFBundleVersion", "")),
                "min_os": str(info.get("MinimumOSVersion", ""))}

    @app.post("/admin/upload")
    async def admin_upload(request: Request, file: UploadFile, csrf: str = Form(""), notes: str = Form("")):
        require_admin(request, csrf)

        async def gen():
            while chunk := await file.read(1 << 20):
                yield chunk
        try:
            return back(await _store_ipa(gen(), notes))
        except HTTPException as e:
            return back(err=str(e.detail))

    @app.post("/admin/api/upload")
    async def api_upload(request: Request, notes: str = ""):
        # release notes: ?notes=... or header X-OTA-Notes (percent-encoded UTF-8, since headers are Latin-1)
        bearer_ok(request)
        notes = notes or unquote(request.headers.get("x-ota-notes", ""))
        return {"ok": True, "message": await _store_ipa(request.stream(), notes)}

    @app.post("/admin/maintenance")
    def admin_maintenance(request: Request, csrf: str = Form("")):
        require_admin(request, csrf)
        if maintenance.busy:
            return back(err="الصيانة تعمل الآن.")
        threading.Thread(target=maintenance.run_once, name="ota-maintenance-manual", daemon=True).start()
        return back("بدأت الصيانة؛ حدّث الصفحة بعد قليل.")

    @app.get("/admin/api/status")
    def api_status(request: Request):
        bearer_ok(request)
        job = db.get("job") or {}
        build = db.get("current_build") or {}
        return JSONResponse({"busy": pipeline.busy, "job": {k: job.get(k) for k in ("state", "error", "summary")},
                             "build": {k: build.get(k) for k in ("id", "version", "build", "created")}})

    return app
