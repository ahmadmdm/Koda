"""Enrollment profile ("Profile Service") that makes iOS send its UDID to the server."""
from __future__ import annotations

import plistlib
import uuid
from pathlib import Path

from . import cms

ATTRIBUTES = ["UDID", "PRODUCT", "VERSION", "DEVICE_NAME"]  # no IMEI / serial


def build(base_url: str, enroll_token: str, *, title: str = "A!", identifier: str = "com.koda.ota.enroll") -> bytes:
    t = f"\u2068{title}\u2069"  # first-strong isolate: "A!" stays "A!" inside Arabic text
    profile = {
        "PayloadType": "Profile Service",
        "PayloadVersion": 1,
        "PayloadIdentifier": f"{identifier}.{enroll_token[:8]}",
        "PayloadUUID": str(uuid.uuid4()).upper(),
        "PayloadDisplayName": f"تسجيل الجهاز في {t}",
        "PayloadDescription": (f"يرسل معرّف هذا الجهاز (UDID) وطرازه واسمه إلى خادم {t} حتى يُجهَّز التطبيق له. "
                               "لا يُثبَّت أي شيء آخر على جهازك."),
        "PayloadOrganization": title,
        "PayloadContent": {
            "URL": f"{base_url}/enroll?token={enroll_token}",
            "DeviceAttributes": ATTRIBUTES,
            "Challenge": enroll_token,
        },
    }
    return plistlib.dumps(profile, fmt=plistlib.FMT_XML)


def maybe_sign(data: bytes, cert_path: Path | None, key_path: Path | None) -> tuple[bytes, bool]:
    """Sign with the TLS certificate when readable (iOS then shows it as verified); else unsigned."""
    try:
        if cert_path and key_path and cert_path.exists() and key_path.exists():
            return cms.sign_der(data, cert_path.read_bytes(), key_path.read_bytes()), True
    except Exception:
        pass
    return data, False


def parse_device_response(body: bytes) -> dict:
    """The device POSTs a PKCS#7 signed plist; accept a bare plist too (some simulators/tools)."""
    try:
        content = cms.signed_content(body)
    except cms.CMSError:
        content = body
    try:
        info = plistlib.loads(content)
    except Exception as e:
        raise ValueError("device response is not a property list") from e
    udid = str(info.get("UDID", "")).strip()
    if not udid or len(udid) > 64 or not all(c.isalnum() or c == "-" for c in udid):
        raise ValueError("device response has no valid UDID")
    return {
        "udid": udid,
        "product": str(info.get("PRODUCT", ""))[:64],
        "version": str(info.get("VERSION", ""))[:32],
        "device_name": str(info.get("DEVICE_NAME", ""))[:100],
        "challenge": str(info.get("CHALLENGE", "")),
    }
