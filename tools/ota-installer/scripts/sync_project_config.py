#!/usr/bin/env python3
"""Regenerate tools/ota-installer/app_config.json from the Xcode project.

Reads (never writes) Koda.xcodeproj/project.pbxproj and the *.entitlements files it references,
and records for every app / app-extension target: bundle id and the entitlements it declares,
with build-setting variables such as $(KODA_ID_PREFIX) resolved.

    python3 tools/ota-installer/scripts/sync_project_config.py
"""
from __future__ import annotations

import json
import plistlib
import re
import sys
from pathlib import Path

REPO = Path(__file__).resolve().parents[3]
PBX = REPO / "Koda.xcodeproj" / "project.pbxproj"
OUT = Path(__file__).resolve().parents[1] / "app_config.json"

SHIPPED_TYPES = {
    "com.apple.product-type.application": "app",
    "com.apple.product-type.app-extension": "appex",
}


def _settings_blocks(text: str) -> dict[str, dict[str, str]]:
    """XCBuildConfiguration id -> buildSettings (string values only)."""
    blocks = {}
    for m in re.finditer(
        r"(\w{24}) /\* (\w+) \*/ = \{\s*isa = XCBuildConfiguration;\s*buildSettings = \{(.*?)\n\t\t\t\};", text, re.S
    ):
        settings = {}
        for k, v in re.findall(r"^\s*([A-Za-z_][\w\[\]=*,\" ]*?) = (.*?);\s*$", m.group(3), re.M):
            settings[k.strip()] = v.strip().strip('"')
        settings["__name__"] = m.group(2)
        blocks[m.group(1)] = settings
    return blocks


def _resolve(value, settings: dict[str, str], depth: int = 0):
    if isinstance(value, str):
        def sub(m):
            key = m.group(1) or m.group(2)
            if key in settings:
                return _resolve(settings[key], settings, depth + 1) if depth < 8 else settings[key]
            raise KeyError(f"unresolved build setting $({key})")
        return re.sub(r"\$\((\w+)\)|\$\{(\w+)\}", sub, value)
    if isinstance(value, list):
        return [_resolve(v, settings, depth) for v in value]
    if isinstance(value, dict):
        return {k: _resolve(v, settings, depth) for k, v in value.items()}
    return value


def main() -> int:
    text = PBX.read_text()
    blocks = _settings_blocks(text)
    project_settings: dict[str, str] = {}
    # project-level Release config (provides KODA_ID_PREFIX, DEVELOPMENT_TEAM)
    m = re.search(r"isa = PBXProject;.*?buildConfigurationList = (\w{24})", text, re.S)
    if m:
        lst = re.search(m.group(1) + r" .*?buildConfigurations = \((.*?)\);", text, re.S)
        for cid in re.findall(r"(\w{24})", lst.group(1)):
            if blocks.get(cid, {}).get("__name__") == "Release":
                project_settings = blocks[cid]

    targets = []
    for t in re.finditer(r"(\w{24}) /\* ([^*]+) \*/ = \{\s*isa = PBXNativeTarget;(.*?)\n\t\t\};", text, re.S):
        body = t.group(3)
        ptype = re.search(r'productType = "([^"]+)"', body).group(1)
        if ptype not in SHIPPED_TYPES:
            continue
        list_id = re.search(r"buildConfigurationList = (\w{24})", body).group(1)
        lst = re.search(list_id + r" .*?buildConfigurations = \((.*?)\);", text, re.S)
        release = next(blocks[c] for c in re.findall(r"(\w{24})", lst.group(1)) if blocks[c]["__name__"] == "Release")
        settings = {**project_settings, **release}
        team = settings.get("DEVELOPMENT_TEAM", "")
        settings.setdefault("TeamIdentifierPrefix", team + ".")
        settings.setdefault("AppIdentifierPrefix", team + ".")
        bundle_id = _resolve(settings["PRODUCT_BUNDLE_IDENTIFIER"], settings)
        settings["PRODUCT_BUNDLE_IDENTIFIER"] = bundle_id
        ent_file = settings.get("CODE_SIGN_ENTITLEMENTS")
        declared = {}
        if ent_file:
            with open(REPO / ent_file, "rb") as f:
                declared = _resolve(plistlib.load(f), settings)
        targets.append({
            "target": t.group(2).strip(),
            "kind": SHIPPED_TYPES[ptype],
            "bundle_id": bundle_id,
            "entitlements_file": ent_file,
            "declared_entitlements": declared,
        })
        team_id = team

    targets.sort(key=lambda x: (x["kind"] != "app", x["bundle_id"]))
    config = {
        "app_title": "A!",
        "team_id": team_id,
        "main_bundle_id": next(t["bundle_id"] for t in targets if t["kind"] == "app"),
        "bundles": targets,
        "_generated_by": "scripts/sync_project_config.py (from project.pbxproj + *.entitlements; do not edit by hand)",
    }
    OUT.write_text(json.dumps(config, indent=2, ensure_ascii=False) + "\n")
    print(f"wrote {OUT}")
    for t in targets:
        print(f"  {t['kind']:5} {t['bundle_id']:40} {sorted(t['declared_entitlements'])}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
