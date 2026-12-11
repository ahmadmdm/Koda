# خادم «التثبيت بالرابط» لتطبيق A!

ترسل رابطًا لأصدقائك؛ يفتحه الصديق في Safari على الآيفون، يثبّت ملف تسجيل صغيرًا يرسل معرّف جهازه (UDID)،
فيسجّل الخادم الجهاز في حسابك عند Apple عبر App Store Connect API، ويُنشئ ملفات توزيع Ad Hoc جديدة، ويعيد توقيع
التطبيق، ثم يظهر للصديق زر «تثبيت». لا تراجع Apple التطبيق، ولا يظهر في أي بحث.

## ما الذي يحدث بالترتيب

1. الصديق يفتح `https://tube.clo0.net/` (أو `/?code=رمز` إن أعطيته رمز دعوة) ويضغط «ابدأ».
2. ينزّل ملف التسجيل ويثبّته من الإعدادات؛ يرسل الجهاز UDID والطراز والإصدار والاسم فقط (بلا IMEI ولا رقم تسلسلي).
3. برمز دعوة صالح: يُقبل فورًا. بدونه: ينتظر موافقتك في `/admin` (وتصلك رسالة Telegram إن فعّلتها).
4. الخادم يسجّل الجهاز، ينشئ ملفات Ad Hoc للتطبيق وللإضافتين (الويدجت والمشاركة)، يوقّع، وتتحول الصفحة إلى زر «تثبيت».

## الأسرار (خارج المستودع)

`/Users/ahmadalmubarak/Documents/koda/installer-secrets/` (صلاحيات 700، والملفات 600):

| الملف | المحتوى |
|---|---|
| `asc.env` | `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_PATH` (مسار ملف ‎.p8) |
| `AuthKey_XXXX.p8` | مفتاح App Store Connect API (دور App Manager يكفي) |
| `server.env` | `ADMIN_PASSWORD` (مولّدة)، و`TELEGRAM_BOT_TOKEN` و`TELEGRAM_CHAT_ID` اختياريًا |

لا يوجد أي سر داخل `tools/ota-installer/`.

## خطواتك

1. **التحقق من المفتاح (قراءة فقط):**
   ```bash
   cd tools/ota-installer
   uv venv -p 3.12 .venv && uv pip install -p .venv/bin/python -r requirements-dev.txt
   OTA_ENV_FILES=../../../installer-secrets/asc.env .venv/bin/python scripts/asc_readonly_check.py
   ```
2. **النشر على الخادم (أمر واحد):**
   ```bash
   tools/ota-installer/deploy/deploy.sh                       # dev@206.168.214.225 و tube.clo0.net افتراضيًا
   ```
   ينسخ الكود إلى `/home/dev/a-installer/app` والأسرار إلى `/home/dev/a-installer/secrets`، ثم
   `sudo docker compose up -d --build`، ثم يفحص `http://127.0.0.1:8197/healthz`.
   على الخادم يجب أن يوجّه Caddy الموقع إلى `127.0.0.1:8197` (انظر `deploy/tube.clo0.net.caddy.example`).
3. **بناء النسخة الأساسية ورفعها:**
   ```bash
   tools/ota-installer/scripts/build-ipa.sh          # archive + export (Ad Hoc)، أو --archive-only
   tools/ota-installer/scripts/upload-ipa.sh         # عبر SSH إلى الحاوية (لا حد Cloudflare لحجم الرفع)
   ```
   يمكنك الرفع أيضًا من صفحة الإدارة. السكربت ينسخ `project.pbxproj` إلى `/tmp/pbx-keep.bak` ويعيده إن تغيّر.
4. **الإدارة:** `https://tube.clo0.net/admin` — الموافقة/الرفض، رموز الدعوة (استخدام واحد أو عدة)، الأجهزة،
   رفع IPA، حالة آخر مهمة وسجلها، وعدد الأجهزة المسجّلة مقابل حد 100.
5. **أول تجربة حقيقية:** ثبّت من آيفونك أنت أولًا. أول مهمة حقيقية تُنشئ شهادة توزيع خاصة بالخادم
   (Apple تسمح بعدد محدود من شهادات Distribution؛ لديك واحدة الآن) وملفات باسم «A! OTA …».

## حدود يجب معرفتها

- Apple: ‏100 جهاز لكل نوع (آيفون، آيباد…) في سنة العضوية. تعطيل جهاز لا يعيد مكانه إلا عند التجديد. لذلك
  الموافقة اليدوية ورموز الدعوة موجودة.
- Ad Hoc للتوزيع المحدود على أشخاص تعرفهم، وليس للعامة. ينتهي ملف التوزيع بعد سنة أو بانتهاء الشهادة؛ الخادم
  يجدد الملفات تلقائيًا عند أي مهمة إن بقي أقل من 30 يومًا.
- كل جهاز جديد يعني ملفات توزيع جديدة ونسخة موقّعة جديدة؛ الأجهزة السابقة لا تحتاج إعادة تثبيت إلا لتحديث التطبيق.
- `itms-services` يتطلب HTTPS بشهادة موثوقة: هنا يوفرها Cloudflare. إن كان لديك عنوان IP فقط في مكان آخر:
  استخدم اسمًا مجانيًا من DuckDNS يشير إلى الـ IP مع Caddy، أو اسم `1-2-3-4.sslip.io`/`nip.io`
  (قد تصطدم بحدود Let's Encrypt المشتركة)، أو Cloudflare Tunnel.
- ملف التسجيل يُقدَّم غير موقّع خلف Cloudflare (iOS يكتب «غير موثّق» — طبيعي). لتوقيعه ضع شهادة موثوقة
  ومفتاحها في الحاوية وحدد `OTA_TLS_CERT` و`OTA_TLS_KEY`.
- لا تفتح ملف SQLite من خارج الحاوية أثناء عملها (وضع WAL)؛ استخدم صفحة الإدارة أو `docker compose exec`.

---

## English (short)

Self-hosted "install by link" for the A! iPhone app: Profile Service enrollment collects the UDID, the
owner approves (or an invite code auto-approves), the server registers the device through the App Store
Connect API, regenerates Ad Hoc profiles for the app and its widget/share extensions, re-signs the base IPA
with `rcodesign` (Linux), and serves an `itms-services://` install page.

- **Layout:** `ota/` (FastAPI app: `web.py` routes, `asc.py` API client + ES256 JWT, `pipeline.py` job,
  `signer.py` rcodesign + pure-Python signature checks, `entitlements.py`, `mobileconfig.py`, `cms.py`,
  `fake_apple.py` simulated API for tests/local runs), `scripts/` (build/upload IPA, read-only API check,
  `sync_project_config.py` -> `app_config.json` from the Xcode project), `deploy/` (Docker Compose + deploy.sh).
- **Run locally (simulated Apple, no real API calls):**
  `OTA_FAKE_APPLE=1 OTA_INSECURE_COOKIES=1 ADMIN_PASSWORD=local-test-password OTA_PUBLIC_HOST=localhost:8000 .venv/bin/uvicorn --factory ota.web:create_app`
- **Tests:** `.venv/bin/python -m pytest` (unit + an end-to-end re-sign of `build/ota/A.ipa` when it and
  `rcodesign` exist).
- **Deploy:** `deploy/deploy.sh [user@host] [domain]` -> Docker on `127.0.0.1:8197`; the host's Caddy/Cloudflare
  terminate TLS. Client IPs come from `CF-Connecting-IP` (`OTA_TRUST_CF_CONNECTING_IP=1`, set in compose).
- **Upload:** `scripts/upload-ipa.sh` (SSH into the container, default) or `--https https://tube.clo0.net`.
- **Pinned tools:** rcodesign (apple-codesign) 0.29.0, SHA-256 checked in the Dockerfile; Python deps in
  `requirements.txt`.
- **Update check (public):** `GET /api/latest` -> `{version, build, manifest_url, itms_url, published_at, notes}`
  of the published build (404 when none; `Cache-Control: no-cache`). Release notes are set at upload:
  the admin form, `POST /admin/api/upload?notes=...`, or header `X-OTA-Notes` (percent-encoded UTF-8).
- **Maintenance (in the app process, every 6 h, first run ~1 min after start; `OTA_MAINTENANCE=0` disables):**
  renews certificate/profiles 14 days before expiry or when revoked/invalid/missing in App Store Connect,
  re-syncs devices (disabled/deleted there -> dropped from the next build), daily SQLite backup to
  `<data>/backups/` (newest 14 kept), deletes build folders except current + previous. Status on `/admin`.
- **If the app's targets or entitlements change:** run `scripts/sync_project_config.py` and redeploy.
