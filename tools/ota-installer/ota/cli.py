"""Small admin CLI, run inside the container.

    python -m ota.cli upload - < A.ipa      # stream an IPA from stdin to the running server
    python -m ota.cli status
    python -m ota.cli invite [uses] [label] [days]   # make an invite code; prints the share link

It talks to the server on 127.0.0.1 inside the container with the admin password from the
environment, so the upload does not pass through Cloudflare (which limits request bodies).
"""
from __future__ import annotations

import sys
import time

import httpx

from .config import merged_env

LOCAL = "http://127.0.0.1:8000"


def _headers() -> dict:
    pw = merged_env().get("ADMIN_PASSWORD", "")
    if not pw:
        sys.exit("ADMIN_PASSWORD is not set")
    return {"Authorization": f"Bearer {pw}"}


def upload(path: str) -> int:
    src = sys.stdin.buffer if path == "-" else open(path, "rb")

    def chunks():
        while chunk := src.read(1 << 20):
            yield chunk

    headers = _headers()
    notes = merged_env().get("OTA_NOTES", "") or __import__("os").environ.get("OTA_NOTES", "")
    if notes:
        from urllib.parse import quote
        headers["X-OTA-Notes"] = quote(notes[:500])
    r = httpx.post(f"{LOCAL}/admin/api/upload", content=chunks(), headers=headers, timeout=600)
    print(r.text)
    if r.status_code != 200:
        return 1
    for _ in range(240):
        time.sleep(5)
        s = httpx.get(f"{LOCAL}/admin/api/status", headers=_headers(), timeout=30).json()
        if not s["busy"]:
            print(s)
            return 0 if s["job"]["state"] == "ok" else 1
    print("still building; see /admin")
    return 1


def status() -> int:
    print(httpx.get(f"{LOCAL}/admin/api/status", headers=_headers(), timeout=30).text)
    return 0


def invite(argv: list[str]) -> int:
    from . import invites
    from .config import Settings
    from .db import DB

    s = Settings.from_env()
    uses = int(argv[0]) if argv else 1
    label = argv[1] if len(argv) > 1 else ""
    days = float(argv[2]) if len(argv) > 2 else None
    code = invites.create(DB(s.data_dir / "ota.sqlite3"), uses, label, days)
    print(f"{code}  {s.base_url}/?code={code}")
    return 0


def main(argv: list[str]) -> int:
    if argv[:1] == ["invite"]:
        return invite(argv[1:])
    if len(argv) >= 2 and argv[0] == "upload":
        return upload(argv[1])
    if argv[:1] == ["status"]:
        return status()
    print(__doc__)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
