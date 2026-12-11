"""manifest.plist for itms-services:// installs."""
from __future__ import annotations

import plistlib
from urllib.parse import quote


def build(ipa_url: str, bundle_id: str, version: str, title: str, icon_small_url: str, icon_large_url: str) -> bytes:
    return plistlib.dumps({"items": [{
        "assets": [
            {"kind": "software-package", "url": ipa_url},
            {"kind": "display-image", "url": icon_small_url, "needs-shine": False},
            {"kind": "full-size-image", "url": icon_large_url, "needs-shine": False},
        ],
        "metadata": {
            "bundle-identifier": bundle_id,
            "bundle-version": version,
            "kind": "software",
            "title": title,
        },
    }]}, fmt=plistlib.FMT_XML)


def itms_url(manifest_url: str) -> str:
    return "itms-services://?action=download-manifest&url=" + quote(manifest_url, safe="")
