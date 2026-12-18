"""FastAPI app: public pages (Arabic, RTL), enrollment, downloads, and the owner's /admin."""
from __future__ import annotations

import ipaddress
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
from urllib.parse import quote, unquote

from fastapi import FastAPI, Form, HTTPException, Request
from fastapi.responses import FileResponse, HTMLResponse, JSONResponse, RedirectResponse, Response
from fastapi.staticfiles import StaticFiles
from fastapi.templating import Jinja2Templates
from starlette.datastructures import UploadFile

from . import access, alerts, auth, invites, manifest, mobileconfig, notify, udid as udids
from .asc import ASCError, load_client
from .config import PACKAGE_DIR, Settings
from .db import DB, ENROLL_TTL, now
from .maintenance import Maintenance
from .pipeline import Pipeline, approve_device, clean_work

log = logging.getLogger("ota.web")
MAX_IPA = 2 * 1024 ** 3
MAX_NOTES = 2000
# Request bodies are capped before anything reads them (413 beyond): every form and API call is tiny,
# the device's enrolment answer is a few KB, and only the two IPA uploads are large (and authenticated
# before their body is read). Without a cap an anonymous POST was buffered whole in memory, or spooled
# to /tmp (a tmpfs in the container) by the multipart parser, before any check ran.
MAX_FORM_BODY = 64 * 1024
MAX_ENROLL_BODY = 256 * 1024
MAX_UPLOAD_FORM = MAX_IPA + 1024 ** 2  # the IPA plus the multipart framing and the small fields
PROXY_HEADERS = ("x-forwarded-for", "forwarded", "x-real-ip", "cf-connecting-ip")
CREDENTIALS = ("k", "t", "g")  # download credentials in /b/... query strings (access.py), in this order
KEY_HEADER = "x-ota-key"       # the app key, sent by the app to /api/latest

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
    access.install_log_redaction()  # before anything can be logged with a credential in it
    db = DB(s.data_dir / "ota.sqlite3")
    udids.migrate(db)
    pipeline = Pipeline(s, db, asc_factory or (lambda: load_client(s)))
    maintenance = Maintenance(s, db, pipeline)
    secret = s.session_secret()
    app_key = s.app_key()
    grace = access.Grace(db, secret, s.keyless_until.timestamp() if s.keyless_until else None)
    pipeline.on_failure = maintenance.after_run = lambda: alerts.check(s, db, grace)
    login_ip = auth.RateLimiter(5, 15 * 60)
    login_global = auth.RateLimiter(30, 15 * 60)
    request_ip = auth.RateLimiter(10, 3600)
    enroll_ip = auth.RateLimiter(30, 3600)
    # wrong download / update credentials per network; no global bucket: anyone could trip that one
    credential_ip = auth.RateLimiter(20, 15 * 60)

    @asynccontextmanager
    async def lifespan(_app):
        if s.maintenance:
            maintenance.start()
        try:
            yield
        finally:
            maintenance.stop()

    app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None, lifespan=lifespan, max_body_size=MAX_FORM_BODY)
    app.state.settings, app.state.db, app.state.pipeline = s, db, pipeline
    app.state.maintenance = maintenance
    app.state.grace = grace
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
        if request.url.path.startswith(("/admin", "/r/", "/i/", "/api/", "/b/")):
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

    def rate_key(request: Request) -> str:
        """Rate-limit bucket: the client address, or its /64 for IPv6 -- one subscriber usually owns a whole
        /64, so per-address buckets were bypassed by simply rotating the address."""
        addr = ip(request)
        try:
            a = ipaddress.ip_address(addr)
        except ValueError:
            return addr
        if a.version == 6:
            if a.ipv4_mapped is not None:
                return str(a.ipv4_mapped)
            return str(ipaddress.IPv6Network((a, 64), strict=False))
        return str(a)

    def local_cli(request: Request) -> bool:
        """`python -m ota.cli` inside the container: a direct loopback connection that no proxy relayed.
        Internet traffic reaches the container through the published port (never from its own loopback)
        and always carries Caddy's/Cloudflare's forwarding headers."""
        host = request.client.host if request.client else ""
        return host in ("127.0.0.1", "::1") and not any(h in request.headers for h in PROXY_HEADERS)

    def render(request: Request, name: str, http_status: int = 200, **ctx) -> HTMLResponse:
        build = db.get("current_build")
        return templates.TemplateResponse(request, name, {"title": title, "build": build, **ctx},
                                          status_code=http_status)

    def get_request(rid: str):
        r = db.one("SELECT * FROM requests WHERE id=?", (rid,))
        if not r:
            raise HTTPException(404)
        return r

    def in_build(build: dict | None, udid: str | None) -> bool:
        return bool(build and udid) and udids.canon(udid) in {udids.canon(u) for u in build.get("udids") or []}

    def effective_status(r) -> str:
        if r["status"] == "awaiting_profile" and now() - r["created_at"] > ENROLL_TTL:
            return "expired"
        if r["status"] == "ready" and not in_build(db.get("current_build"), r["udid"]):
            return "approved"  # e.g. a rebuild dropped the device; next job brings it back
        return r["status"]

    # --- public pages ------------------------------------------------------------------------------
    @app.get("/", response_class=HTMLResponse)
    def landing(request: Request, code: str = ""):
        rid = request.cookies.get("__Host-install", "")
        response = render(request, "landing.html", code=invites.normalize(code),
                          returning=rid if rid and request_token_ok(rid) else None)
        response.headers["Cache-Control"] = "private, no-store"
        return response

    @app.post("/request")
    def new_request(request: Request, name: str = Form(""), code: str = Form("")):
        if request_ip.blocked(rate_key(request)):
            return render(request, "landing.html", http_status=429, code=invites.normalize(code),
                          error="طلبات كثيرة من هذه الشبكة. حاول لاحقًا.")
        request_ip.hit(rate_key(request))
        code = invites.normalize(code)
        if code and not invites.is_valid(db, code):
            return render(request, "landing.html", http_status=400, code=code,
                          error="رمز الدعوة غير صحيح أو مستخدم بالكامل. اتركه فارغًا لترسل طلبًا ينتظر الموافقة.")
        rid, token = secrets.token_urlsafe(18), secrets.token_urlsafe(24)
        db.x("INSERT INTO requests(id,enroll_token,created_at,updated_at,note,invite_code,status,ip) "
             "VALUES(?,?,?,?,?,?, 'awaiting_profile', ?)",
             (rid, token, now(), now(), mobileconfig.one_line(name, 60), code or None, ip(request)))
        return RedirectResponse(f"/r/{rid}", status_code=303)

    @app.get("/r/{rid}", response_class=HTMLResponse)
    def status_page(request: Request, rid: str):
        r = db.one("SELECT * FROM requests WHERE id=?", (rid,))
        if not r:  # unknown, or a request that never enrolled and was deleted after it expired
            return render(request, "status.html", http_status=404, r={"id": ""}, status="expired",
                          status_text=STATUS_TEXT["expired"], job={})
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

    @app.post("/enroll", max_body_size=MAX_ENROLL_BODY)
    async def enroll(request: Request, token: str = ""):
        if enroll_ip.blocked(rate_key(request)):
            raise HTTPException(429)
        enroll_ip.hit(rate_key(request))
        if not token:
            raise HTTPException(400)
        # the token first: an unknown, used or expired one never gets its body read
        r = db.one("SELECT * FROM requests WHERE enroll_token=?", (token,))
        if not r or r["enroll_used"] or now() - r["created_at"] > ENROLL_TTL:
            raise HTTPException(403, "invalid or used token")
        body = await request.body()  # at most MAX_ENROLL_BODY bytes; 413 beyond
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
        if in_build(build, udid):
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

    def with_credential(url: str, cred: tuple[str, str]) -> str:
        return f"{url}?{cred[0]}={quote(cred[1], safe='')}"

    def manifest_url(build_id: str, cred: tuple[str, str]) -> str:
        return with_credential(f"{s.base_url}/b/{build_id}/manifest.plist", cred)

    @app.get("/i/{rid}", response_class=HTMLResponse)
    def install_page(request: Request, rid: str):
        r = get_request(rid)
        build = db.get("current_build")
        if effective_status(r) != "ready" or not build:
            return RedirectResponse(f"/r/{rid}", status_code=303)
        # this request's own link: it stops working once the request is no longer ready
        url = manifest.itms_url(manifest_url(build["id"], ("t", r["id"])))
        companion = None
        if build.get("lumen"):
            companion = manifest.itms_url(with_credential(f"{s.base_url}/b/{build['id']}/lumen.plist", ("t", rid)))
        response = render(request, "install.html", r=r, itms=url, lumen_url=companion, build=build)
        response.set_cookie("__Host-install", rid, max_age=90 * 86400, secure=True, httponly=True, samesite="lax")
        return response

    def build_dir(build_id: str) -> Path:
        d = (s.data_dir / "builds" / build_id)
        if "/" in build_id or ".." in build_id or not (d / "A.ipa").exists():
            raise HTTPException(404)
        return d

    def builds_on_offer() -> dict[str, dict]:
        """The current and the previous build: the only ones a credential opens (an install that started
        just before a new build was published can still finish)."""
        out = {}
        for k in ("previous_build", "current_build"):
            b = db.get(k) or {}
            if b.get("id"):
                out[b["id"]] = b
        return out

    def request_token_ok(token: str) -> bool:
        if len(token) > 64:
            return False
        r = db.one("SELECT * FROM requests WHERE id=?", (token,))
        return bool(r) and access.same(token, r["id"]) and effective_status(r) == "ready"

    def download_credential(request: Request, build_id: str, *, companion=False) -> tuple[tuple[str, str], dict]:
        """(the query credential that lets this client download `build_id`, that build). Everything else is the
        same 404 as a file that does not exist (nothing to learn from it); 429 once this network sent too many
        wrong ones."""
        q = request.query_params
        given = next(((p, q[p]) for p in CREDENTIALS if q.get(p)), None)
        if given is None:
            raise HTTPException(404)
        bucket = "credential:" + rate_key(request)
        if credential_ip.blocked(bucket):
            raise HTTPException(429)
        param, value = given
        if param == "k":
            valid = not companion and access.same(value, app_key)
        elif param == "t":
            valid = request_token_ok(value)
        else:
            valid = (access.grace_token_ok(secret, "lumen:" + build_id, value, time.time())
                     if companion else grace.token_ok(value, build_id))
        if not valid:
            credential_ip.hit(bucket)
            raise HTTPException(404)
        build = builds_on_offer().get(build_id)
        if build is None or (companion and not build.get("lumen")):
            raise HTTPException(404)
        return (param, value), build

    @app.api_route("/b/{build_id}/manifest.plist", methods=["GET", "HEAD"])
    def manifest_plist(request: Request, build_id: str):
        cred, build = download_credential(request, build_id)
        build_dir(build_id)
        # the IPA URL carries the same credential: iOS fetches it with nothing else
        body = manifest.build(with_credential(f"{s.base_url}/b/{build_id}/A.ipa", cred),
                              build.get("bundle_id") or s.app_config["main_bundle_id"],
                              build.get("version") or "1.0", title, f"{s.base_url}/static/icon-57.png",
                              f"{s.base_url}/static/icon-512.png")
        return Response(body, media_type="text/xml")

    @app.api_route("/b/{build_id}/A.ipa", methods=["GET", "HEAD"])
    def ipa_file(request: Request, build_id: str):
        download_credential(request, build_id)
        return FileResponse(build_dir(build_id) / "A.ipa", media_type="application/octet-stream",
                            filename="A.ipa")

    @app.api_route("/b/{build_id}/lumen.plist", methods=["GET", "HEAD"])
    def lumen_manifest(request: Request, build_id: str):
        cred, build = download_credential(request, build_id, companion=True)
        info = build["lumen"]
        if not (build_dir(build_id) / "Lumen.ipa").is_file():
            raise HTTPException(404)
        url = with_credential(f"{s.base_url}/b/{build_id}/Lumen.ipa", cred)
        icon = f"{s.base_url}/static/lumen.png"
        body = manifest.build(url, info["bundle_id"], info["version"], "Lumen", icon, icon)
        return Response(body, media_type="text/xml")

    @app.api_route("/b/{build_id}/Lumen.ipa", methods=["GET", "HEAD"])
    def lumen_file(request: Request, build_id: str):
        download_credential(request, build_id, companion=True)
        path = build_dir(build_id) / "Lumen.ipa"
        if not path.is_file():
            raise HTTPException(404)
        return FileResponse(path, media_type="application/octet-stream", filename="Lumen.ipa")

    @app.get("/healthz")
    def health():
        return {"ok": True}

    @app.get("/api/latest")
    def latest(request: Request):
        """The app's update check. Download links (manifest_url, itms_url) only for the app key in X-OTA-Key, or,
        during the keyless grace period, with a short-lived token for apps built before the key existed.
        Anyone else gets the version, the build, the date and the notes: nothing to download with."""
        build = db.get("current_build")
        headers = {"Cache-Control": "no-store", "Vary": "X-OTA-Key"}
        if not build or not build.get("id"):
            return JSONResponse({"error": "no build"}, status_code=404, headers=headers)
        given = request.headers.get(KEY_HEADER, "").strip()
        cred = None
        if given:
            bucket = "credential:" + rate_key(request)
            if credential_ip.blocked(bucket):
                return JSONResponse({"error": "too many requests"}, status_code=429, headers=headers)
            if access.same(given, app_key):
                cred = ("k", app_key)
            else:
                credential_ip.hit(bucket)
        if cred is None:  # no key, or a wrong one: an app from before the key, or a stranger
            access.record_keyless(db, now(), bad_key=bool(given), user_agent=request.headers.get("user-agent", ""))
            if grace.active():
                cred = ("g", grace.token(build["id"]))
        body = {"version": build.get("version", ""), "build": build.get("build", "")}
        if cred:
            url = manifest_url(build["id"], cred)
            body.update(manifest_url=url, itms_url=manifest.itms_url(url))
            if cred[0] == "k" and build.get("lumen"):
                # A short-lived, app-specific link. Legacy keyless update links cannot open Lumen.
                token = access.grace_token(secret, "lumen:" + build["id"], int(time.time()) + 1800)
                body["lumen_manifest"] = with_credential(f"{s.base_url}/b/{build['id']}/lumen.plist", ("g", token))
        published = datetime.fromtimestamp(build.get("created") or 0, timezone.utc)
        body.update(published_at=published.strftime("%Y-%m-%dT%H:%M:%SZ"), notes=build.get("notes") or None)
        return JSONResponse(body, headers=headers)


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
        given = h[7:] if h.startswith("Bearer ") else None
        if local_cli(request):
            # The in-container CLI (the SSH upload / auto-publish path) reads ADMIN_PASSWORD from the same
            # environment, so a lockout cannot protect anything here -- but the global lockout below, which
            # anyone on the internet can keep tripped with a few wrong /admin/login posts, blocked publishing.
            if given is not None and auth.check_password(given, s.admin_password):
                return True
            raise HTTPException(401)
        key = "bearer:" + rate_key(request)
        if login_ip.blocked(key) or login_global.blocked("all"):
            raise HTTPException(429, "too many failed attempts; wait 15 minutes")
        if given is not None and auth.check_password(given, s.admin_password):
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
                      maint_busy=maintenance.busy, enabled_maint=s.maintenance,
                      alerts=alerts.evaluate(s, db, grace), telegram=alerts.telegram_configured(s), **_update_info())

    def _update_info() -> dict:
        st = grace.state()
        until = grace.until()
        if st.get("ended_at") and float(st["ended_at"]) <= until:
            source = "أنهيتها يدويًا"
        elif s.keyless_until is not None:
            source = "OTA_KEYLESS_UNTIL"
        else:
            source = f"{access.GRACE_DAYS} يومًا بعد أول تشغيل لهذا الإصدار"
        return {"keyless": access.keyless_stats(db, now()), "grace_active": grace.active(), "grace_until": until,
                "grace_source": source, "grace_hours": access.GRACE_TOKEN_TTL // 3600,
                "audit": db.get("request_audit") or {}}

    def _base_info():
        f = s.data_dir / "uploads" / "base.ipa"
        meta = db.get("base_ipa")
        return {**(meta or {}), "size": f.stat().st_size} if f.exists() else None

    @app.post("/admin/login")
    def admin_login(request: Request, password: str = Form("")):
        key = rate_key(request)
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

    @app.post("/admin/keyless/end")
    def admin_end_grace(request: Request, csrf: str = Form(""), confirm: str = Form("")):
        require_admin(request, csrf)
        if confirm != "1":
            return back(err="ضع علامة التأكيد أولًا.")
        grace.end_now()
        return back("انتهت فترة السماح: فحوص التحديث بلا مفتاح لم تعد تحصل على روابط تنزيل.")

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

    @app.post("/admin/upload", max_body_size=MAX_UPLOAD_FORM)
    async def admin_upload(request: Request):
        # No File/Form parameters: FastAPI parses those before the handler runs, so an anonymous POST had
        # its whole multipart body spooled to /tmp first. The session cookie is checked before the body
        # is touched; the CSRF token (a form field) right after parsing.
        if not session_of(request):
            raise HTTPException(401)
        form = await request.form(max_files=1, max_fields=8)
        try:
            csrf, notes, file = form.get("csrf"), form.get("notes"), form.get("file")
            require_admin(request, csrf if isinstance(csrf, str) else None)
            if not isinstance(file, UploadFile):
                return back(err="لم يُرفق ملف IPA.")

            async def gen():
                while chunk := await file.read(1 << 20):
                    yield chunk
            try:
                return back(await _store_ipa(gen(), notes if isinstance(notes, str) else ""))
            except HTTPException as e:
                return back(err=str(e.detail))
        finally:
            await form.close()

    @app.post("/admin/api/upload", max_body_size=MAX_IPA)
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
