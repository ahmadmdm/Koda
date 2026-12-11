#!/usr/bin/env python3
"""Read-only check of the App Store Connect API key and of what the installer will need.

Only GET requests are possible: the HTTP transport refuses anything else.

    OTA_ENV_FILES=../installer-secrets/asc.env .venv/bin/python scripts/asc_readonly_check.py
"""
from __future__ import annotations

import sys
from collections import Counter
from pathlib import Path

import httpx

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from ota.asc import ASCClient, ASCError  # noqa: E402
from ota.config import merged_env  # noqa: E402


class ReadOnlyTransport(httpx.HTTPTransport):
    def handle_request(self, request: httpx.Request) -> httpx.Response:
        if request.method != "GET":
            raise RuntimeError(f"read-only check: refusing {request.method} {request.url.path}")
        return super().handle_request(request)


def main() -> int:
    import json
    env = merged_env()
    for k in ("ASC_ISSUER_ID", "ASC_KEY_ID", "ASC_KEY_PATH"):
        if not env.get(k):
            print(f"missing {k} (set OTA_ENV_FILES=/path/to/asc.env)")
            return 2
    cfg = json.loads((Path(__file__).resolve().parents[1] / "app_config.json").read_text())
    c = ASCClient(env["ASC_ISSUER_ID"], env["ASC_KEY_ID"], Path(env["ASC_KEY_PATH"]).read_bytes(),
                  transport=ReadOnlyTransport())
    ok = True
    try:
        devices = c.list_devices(platform="IOS")
        by = Counter((d["attributes"].get("deviceClass"), d["attributes"].get("status")) for d in devices)
        print(f"devices (iOS): {len(devices)}  " + ", ".join(f"{k[0]}/{k[1]}={v}" for k, v in sorted(by.items())))
        if devices:
            print("  device attribute keys:", sorted(devices[0]["attributes"]))
        print(f"  enabled iPhone/iPad/iPod: {len(c.enabled_ios_devices())}")
        for b in cfg["bundles"]:
            try:
                r = c.find_bundle_id(b["bundle_id"])
                print(f"bundle id {b['bundle_id']}: OK (resource {r['id']}, platform {r['attributes'].get('platform')})")
                print("  capabilities:", c.capabilities(r["id"]))
            except ASCError as e:
                ok = False
                print(f"bundle id {b['bundle_id']}: MISSING -- {e}")
        certs = c.list_certificates("DISTRIBUTION")
        print(f"DISTRIBUTION certificates: {len(certs)}")
        for x in certs:
            a = x["attributes"]
            print(f"  {x['id']}  {a.get('name')}  expires {a.get('expirationDate')}")
        legacy = c.list_certificates("IOS_DISTRIBUTION")
        print(f"IOS_DISTRIBUTION (legacy) certificates: {len(legacy)}")
        profiles = list(c.paginate("/v1/profiles", "list profiles", {"filter[profileType]": "IOS_APP_ADHOC"}))
        print(f"Ad Hoc profiles: {len(profiles)}")
        for p in profiles:
            a = p["attributes"]
            print(f"  {a.get('name')!r}  state {a.get('profileState')}  expires {a.get('expirationDate')}")
        print(f"'A! OTA' profiles: {len(c.list_profiles(env.get('OTA_PROFILE_PREFIX', 'A! OTA')))}")
    except ASCError as e:
        print(f"ERROR: {e}")
        return 1
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
