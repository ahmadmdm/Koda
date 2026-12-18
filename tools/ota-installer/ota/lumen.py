"""Optional iPhone companion. Only the operator can stage its source via SSH."""
import plistlib
from pathlib import Path

from . import access, ipa

SOURCE_ID = "app.lumen.player"
BUNDLE_ID = "com.koda.lumen.t45n44"


def prepare(base: Path, root: Path) -> ipa.Bundle:
    ipa.extract(base, root)
    app = ipa.main_app(root)
    bundles = ipa.provisioned_bundles(app)
    info = bundles[-1].info
    if (len(bundles) != 1 or info["CFBundleIdentifier"] != SOURCE_ID or
            info.get("CFBundleExecutable") != "Lumen" or "iPhoneOS" not in info.get("CFBundleSupportedPlatforms", [])):
        raise ipa.IPAError("Expected the standalone Lumen iPhone app")
    if (app / access.BUNDLE_KEY_FILE).exists() or any(p.is_symlink() for p in app.rglob("*")):
        raise ipa.IPAError("Unexpected key or link in Lumen")
    info["CFBundleIdentifier"] = BUNDLE_ID
    (app / "Info.plist").write_bytes(plistlib.dumps(info, fmt=plistlib.FMT_BINARY))
    return ipa.provisioned_bundles(app)[0]
