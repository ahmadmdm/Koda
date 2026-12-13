"""Settings, all read from environment variables (see deploy/ota.env.example)."""
from __future__ import annotations

import datetime as dt
import json
import os
import secrets
from dataclasses import dataclass, field
from pathlib import Path

from . import access

PACKAGE_DIR = Path(__file__).resolve().parent
DEFAULT_APP_CONFIG = PACKAGE_DIR.parent / "app_config.json"


def read_env_file(path: Path) -> dict[str, str]:
    """KEY=VALUE lines (as in installer-secrets/asc.env); `export`, comments and quotes allowed."""
    out: dict[str, str] = {}
    for raw in Path(path).read_text().splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.removeprefix("export ").split("=", 1)
        v = v.strip()
        if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
            v = v[1:-1]
        out[k.strip()] = v
    return out


def merged_env(env: dict | None = None) -> dict[str, str]:
    """os.environ (or `env`) on top of the files listed in OTA_ENV_FILES (comma-separated)."""
    base = dict(os.environ if env is None else env)
    merged: dict[str, str] = {}
    for f in filter(None, (p.strip() for p in base.get("OTA_ENV_FILES", "").split(","))):
        merged.update(read_env_file(Path(f)))
    merged.update({k: v for k, v in base.items() if v != ""})
    return merged


def _bool(v: str | None) -> bool:
    return (v or "").strip().lower() in {"1", "true", "yes", "on"}


def parse_until(v: str | None) -> dt.datetime | None:
    """OTA_KEYLESS_UNTIL: an ISO date (midnight UTC) or date-time; empty = unset."""
    v = (v or "").strip()
    if not v:
        return None
    try:
        t = dt.datetime.fromisoformat(v.replace("Z", "+00:00"))
    except ValueError:
        raise SystemExit("OTA_KEYLESS_UNTIL must be an ISO date or date-time, e.g. 2027-01-05 or "
                         "2027-01-05T18:00:00Z (a past date ends the keyless grace period).") from None
    return t if t.tzinfo else t.replace(tzinfo=dt.timezone.utc)


@dataclass
class Settings:
    data_dir: Path
    public_host: str                    # e.g. ota.example.com (no scheme)
    admin_password: str
    asc_issuer_id: str = ""
    asc_key_id: str = ""
    asc_key_path: Path | None = None    # AuthKey_XXXX.p8
    telegram_bot_token: str = ""
    telegram_chat_id: str = ""
    tls_cert_path: Path | None = None   # used to sign the enrollment .mobileconfig
    tls_key_path: Path | None = None
    rcodesign: str = "rcodesign"
    fake_apple: bool = False            # local development / tests: simulated App Store Connect
    profile_name_prefix: str = "A! OTA"
    device_limit: int = 100
    secure_cookies: bool = True
    trust_cf_ip: bool = False           # use CF-Connecting-IP as the client address
    maintenance: bool = True            # background renewal / device sync / backups (OTA_MAINTENANCE=0 to disable)
    keyless_until: dt.datetime | None = None  # OTA_KEYLESS_UNTIL: end of the keyless update grace (see access.py)
    app_config_path: Path = DEFAULT_APP_CONFIG
    app_config: dict = field(default_factory=dict)
    _app_key: str = field(default="", repr=False, compare=False)

    @property
    def base_url(self) -> str:
        scheme = "http" if self.public_host.startswith(("localhost", "127.0.0.1")) else "https"
        return f"{scheme}://{self.public_host}"

    @property
    def asc_configured(self) -> bool:
        return bool(self.asc_issuer_id and self.asc_key_id and self.asc_key_path and self.asc_key_path.exists())

    @classmethod
    def from_env(cls, env: dict | None = None) -> "Settings":
        e = merged_env(env)
        data_dir = Path(e.get("OTA_DATA_DIR", "./data")).resolve()
        app_config_path = Path(e.get("OTA_APP_CONFIG", str(DEFAULT_APP_CONFIG)))
        pw = e.get("ADMIN_PASSWORD", "")
        if len(pw) < 12:
            raise SystemExit("ADMIN_PASSWORD must be set (12+ characters).")

        def p(name):
            v = e.get(name, "").strip()
            return Path(v) if v else None

        s = cls(
            data_dir=data_dir,
            public_host=e.get("OTA_PUBLIC_HOST", "localhost:8000").strip().removeprefix("https://").rstrip("/"),
            admin_password=pw,
            asc_issuer_id=e.get("ASC_ISSUER_ID", "").strip(),
            asc_key_id=e.get("ASC_KEY_ID", "").strip(),
            asc_key_path=p("ASC_KEY_PATH"),
            telegram_bot_token=e.get("TELEGRAM_BOT_TOKEN", "").strip(),
            telegram_chat_id=e.get("TELEGRAM_CHAT_ID", "").strip(),
            tls_cert_path=p("OTA_TLS_CERT"),
            tls_key_path=p("OTA_TLS_KEY"),
            rcodesign=e.get("RCODESIGN", "rcodesign"),
            fake_apple=_bool(e.get("OTA_FAKE_APPLE")),
            profile_name_prefix=e.get("OTA_PROFILE_PREFIX", "A! OTA"),
            device_limit=int(e.get("OTA_DEVICE_LIMIT", "100")),
            secure_cookies=not _bool(e.get("OTA_INSECURE_COOKIES")),
            trust_cf_ip=_bool(e.get("OTA_TRUST_CF_CONNECTING_IP")),
            maintenance=e.get("OTA_MAINTENANCE", "1").strip().lower() not in {"0", "false", "no", "off"},
            keyless_until=parse_until(e.get("OTA_KEYLESS_UNTIL")),
            app_config_path=app_config_path,
        )
        s.load_app_config()
        return s

    def load_app_config(self) -> None:
        self.app_config = json.loads(self.app_config_path.read_text())

    def ensure_dirs(self) -> None:
        for sub in ("", "builds", "uploads", "signing", "profiles", "work", "backups"):
            d = self.data_dir / sub
            d.mkdir(parents=True, exist_ok=True)
        os.chmod(self.data_dir / "signing", 0o700)

    def session_secret(self) -> bytes:
        """Random per-install secret (for CSRF tokens and grace links), kept in the data dir."""
        f = self.data_dir / "signing" / "session.key"
        if not f.exists():
            f.write_bytes(secrets.token_bytes(32))
            os.chmod(f, 0o600)
        return f.read_bytes()

    def app_key(self) -> str:
        """The server-wide update key written into every signed build (access.py); generated once, never logged."""
        if not self._app_key:
            self._app_key = access.load_or_create_key(self.data_dir / "signing" / access.KEY_FILE)
        return self._app_key
