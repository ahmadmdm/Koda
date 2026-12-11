"""Provisioning profile parsing and per-bundle entitlements derivation."""
from __future__ import annotations

import plistlib
from typing import Any

from . import cms

# Always taken from the profile (Xcode adds these to every signed iOS bundle).
BASE_KEYS = ("application-identifier", "com.apple.developer.team-identifier")
# Keys whose value the profile decides (distribution vs development environments).
PROFILE_VALUE_KEYS = {"aps-environment", "com.apple.developer.icloud-container-environment"}
# Never copied from a declaration.
NEVER = {"get-task-allow", "beta-reports-active"}


def parse_profile(data: bytes) -> dict:
    """Decode a .mobileprovision (CMS-signed plist) into a dict."""
    return plistlib.loads(cms.signed_content(data))


def _matches(value: Any, allowed: Any) -> bool:
    if isinstance(allowed, str) and allowed.endswith("*") and isinstance(value, str):
        return value.startswith(allowed[:-1])
    return value == allowed


def derive(profile_entitlements: dict, declared: dict, team_id: str, bundle_id: str) -> tuple[dict, list[str]]:
    """Entitlements for one bundle: what the app declares, restricted to what its profile grants.

    Returns (entitlements, warnings).
    """
    pe = profile_entitlements
    warnings: list[str] = []
    app_id = f"{team_id}.{bundle_id}"
    if pe.get("application-identifier") != app_id:
        raise ValueError(f"profile is for {pe.get('application-identifier')!r}, not {app_id!r}")
    out: dict[str, Any] = {k: pe[k] for k in BASE_KEYS if k in pe}
    out.setdefault("com.apple.developer.team-identifier", team_id)
    out["get-task-allow"] = False  # Ad Hoc: no debugger

    for key, value in declared.items():
        if key in BASE_KEYS or key in NEVER:
            continue
        if key not in pe:
            warnings.append(f"{bundle_id}: {key} is declared by the app but not granted by its profile; left out")
            continue
        granted = pe[key]
        if key in PROFILE_VALUE_KEYS:
            out[key] = granted
        elif isinstance(value, list):
            allowed_list = granted if isinstance(granted, list) else [granted]
            kept = [v for v in value if any(_matches(v, a) for a in allowed_list)]
            dropped = [v for v in value if v not in kept]
            if dropped:
                warnings.append(f"{bundle_id}: {key} values {dropped} not granted by the profile; left out")
            if kept:
                out[key] = kept
        elif isinstance(value, bool):
            if granted is True or granted == value or isinstance(granted, (list, str)):
                out[key] = value
            else:
                warnings.append(f"{bundle_id}: {key}={value} not granted by the profile; left out")
        else:
            if _matches(value, granted) or (isinstance(granted, list) and any(_matches(value, g) for g in granted)):
                out[key] = value
            else:
                warnings.append(f"{bundle_id}: {key}={value!r} not granted by the profile ({granted!r}); left out")
    return out, warnings


def to_xml(entitlements: dict) -> bytes:
    return plistlib.dumps(entitlements, fmt=plistlib.FMT_XML, sort_keys=True)
