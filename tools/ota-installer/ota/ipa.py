"""IPA handling: safe unzip/zip (keeping Unix modes and symlinks) and bundle discovery."""
from __future__ import annotations

import os
import plistlib
import stat
import zipfile
from dataclasses import dataclass
from pathlib import Path

MAX_TOTAL = 4 * 1024 ** 3  # refuse archives that expand beyond 4 GiB


class IPAError(ValueError):
    pass


def _safe_target(root: Path, name: str) -> Path:
    if name.startswith("/") or "\\" in name:
        raise IPAError(f"unsafe path in archive: {name!r}")
    target = (root / name).resolve()
    if target != root and root not in target.parents:
        raise IPAError(f"path escapes archive root: {name!r}")
    return target


def extract(ipa: Path, dest: Path) -> None:
    dest.mkdir(parents=True, exist_ok=True)
    root = dest.resolve()
    with zipfile.ZipFile(ipa) as z:
        infos = z.infolist()
        if sum(i.file_size for i in infos) > MAX_TOTAL:
            raise IPAError("archive is too large")
        links = []
        for info in infos:
            name = info.filename
            if name.startswith("__MACOSX/"):
                continue
            target = _safe_target(root, name)
            mode = info.external_attr >> 16
            if info.is_dir():
                target.mkdir(parents=True, exist_ok=True)
                continue
            if stat.S_ISLNK(mode):
                links.append((target, z.read(info).decode()))
                continue
            target.parent.mkdir(parents=True, exist_ok=True)
            with z.open(info) as src, open(target, "wb") as out:
                while chunk := src.read(1 << 20):
                    out.write(chunk)
            perm = stat.S_IMODE(mode)
            os.chmod(target, perm if perm else 0o644)
        for target, link in links:
            resolved = (target.parent / link).resolve()
            if os.path.isabs(link) or (resolved != root and root not in resolved.parents):
                raise IPAError(f"symlink escapes archive root: {link!r}")
            target.parent.mkdir(parents=True, exist_ok=True)
            os.symlink(link, target)
    if not list((dest / "Payload").glob("*.app")):
        raise IPAError("not an IPA: no Payload/*.app inside")


def pack(src_dir: Path, ipa: Path) -> None:
    """Zip src_dir (containing Payload/) into ipa, keeping modes and symlinks."""
    tmp = ipa.with_suffix(".tmp")
    with zipfile.ZipFile(tmp, "w", zipfile.ZIP_DEFLATED, compresslevel=6) as z:
        for dirpath, dirnames, filenames in os.walk(src_dir, followlinks=False):
            dirnames.sort()
            rel_dir = os.path.relpath(dirpath, src_dir)
            entries = []
            for d in list(dirnames):
                full = os.path.join(dirpath, d)
                if os.path.islink(full):  # symlinked directory: store as link, don't descend
                    dirnames.remove(d)
                    entries.append(d)
            entries += filenames
            if rel_dir != ".":
                zi = zipfile.ZipInfo(rel_dir.replace(os.sep, "/") + "/")
                zi.external_attr = (stat.S_IFDIR | 0o755) << 16 | 0x10
                z.writestr(zi, b"")
            for name in sorted(entries):
                full = os.path.join(dirpath, name)
                arc = os.path.normpath(os.path.join(rel_dir, name)).replace(os.sep, "/")
                st = os.lstat(full)
                if stat.S_ISLNK(st.st_mode):
                    zi = zipfile.ZipInfo(arc)
                    zi.create_system = 3
                    zi.external_attr = (stat.S_IFLNK | 0o755) << 16
                    z.writestr(zi, os.readlink(full))
                else:
                    zi = zipfile.ZipInfo.from_file(full, arc)
                    zi.create_system = 3
                    zi.external_attr = (stat.S_IFREG | stat.S_IMODE(st.st_mode)) << 16
                    zi.compress_type = zipfile.ZIP_DEFLATED
                    with open(full, "rb") as f, z.open(zi, "w") as out:
                        while chunk := f.read(1 << 20):
                            out.write(chunk)
    os.replace(tmp, ipa)


@dataclass
class Bundle:
    path: Path          # absolute
    rel: str            # relative to the .app ("" for the app itself)
    bundle_id: str
    kind: str           # app | appex | watchapp | appclip
    info: dict


def read_info(bundle: Path) -> dict:
    with open(bundle / "Info.plist", "rb") as f:
        return plistlib.load(f)


def main_app(extracted: Path) -> Path:
    apps = sorted((extracted / "Payload").glob("*.app"))
    if len(apps) != 1:
        raise IPAError("expected exactly one .app in Payload/")
    return apps[0]


def provisioned_bundles(app: Path) -> list[Bundle]:
    """Bundles that need their own profile, deepest first (sign order); the app is last."""
    found: list[Bundle] = []
    for path in sorted(app.rglob("*")):
        if path.suffix not in (".appex", ".app") or not path.is_dir() or path.is_symlink():
            continue
        if not (path / "Info.plist").exists():
            continue
        info = read_info(path)
        rel = str(path.relative_to(app))
        kind = "appex" if path.suffix == ".appex" else ("appclip" if "AppClips" in rel else "watchapp")
        found.append(Bundle(path, rel, info["CFBundleIdentifier"], kind, info))
    found.sort(key=lambda b: -b.rel.count("/"))
    found.append(Bundle(app, "", read_info(app)["CFBundleIdentifier"], "app", read_info(app)))
    return found
