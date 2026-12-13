"""Re-signing with rcodesign (apple-codesign), which runs on Linux and macOS.

Order: every nested bundle that has its own profile (app extensions) is signed first, with its own
embedded.mobileprovision and entitlements; then the app itself, with those already-signed bundles
excluded from re-signing (rcodesign still seals them into the app's CodeResources). Frameworks inside
any bundle are signed by rcodesign as part of their parent, without entitlements.
"""
from __future__ import annotations

import hashlib
import plistlib
import shutil
import struct
import subprocess
from pathlib import Path

from . import entitlements as ents
from .ipa import Bundle


class SignError(RuntimeError):
    pass


def _run(cmd: list[str], what: str) -> str:
    p = subprocess.run(cmd, capture_output=True, text=True)
    if p.returncode != 0:
        tail = "\n".join((p.stderr or p.stdout).strip().splitlines()[-15:])
        raise SignError(f"{what} failed (exit {p.returncode}):\n{tail}")
    return p.stdout


def rcodesign_version(rcodesign: str) -> str:
    return _run([rcodesign, "--version"], "rcodesign --version").strip()


def sign_bundles(bundles: list[Bundle], profiles: dict[str, bytes], entitlements: dict[str, dict],
                 key_pem: Path, cert_pem: Path, workdir: Path, rcodesign: str = "rcodesign",
                 team_id: str | None = None, chain_pem: Path | None = None) -> None:
    """bundles: deepest first, main app last (ipa.provisioned_bundles order)."""
    workdir.mkdir(parents=True, exist_ok=True)
    for b in bundles:
        if b.bundle_id not in profiles:
            raise SignError(f"no provisioning profile for {b.bundle_id} ({b.rel or 'main app'})")
        (b.path / "embedded.mobileprovision").write_bytes(profiles[b.bundle_id])
        shutil.rmtree(b.path / "SC_Info", ignore_errors=True)  # App Store DRM leftovers
        ent_file = workdir / f"{b.bundle_id}.entitlements.plist"
        ent_file.write_bytes(ents.to_xml(entitlements[b.bundle_id]))
        cmd = [rcodesign, "sign", "--pem-file", str(key_pem), "--pem-file", str(cert_pem),
               "--timestamp-url", "none", "--entitlements-xml-file", str(ent_file)]
        if team_id:
            cmd += ["--team-name", team_id]
        if chain_pem:
            cmd += ["--pem-file", str(chain_pem)]
        # don't re-sign provisioned bundles inside this one: they were signed before it (deepest first)
        for other in bundles:
            if other.path != b.path and b.path in other.path.parents:
                rel = str(other.path.relative_to(b.path))
                cmd += ["--exclude", rel, "--exclude", rel + "/**"]
        cmd.append(str(b.path))
        _run(cmd, f"signing {b.rel or b.path.name}")


# --- verification (pure Python, works on Linux) ---------------------------------------------------
LC_CODE_SIGNATURE = 0x1D
CSMAGIC_EMBEDDED_SIGNATURE = 0xFADE0CC0
CSMAGIC_EMBEDDED_ENTITLEMENTS = 0xFADE7171
CSMAGIC_BLOBWRAPPER = 0xFADE0B01


def _slices(data: bytes) -> list[bytes]:
    magic = struct.unpack(">I", data[:4])[0]
    if magic in (0xCAFEBABE, 0xCAFEBABF):
        n = struct.unpack(">I", data[4:8])[0]
        out = []
        size = 20 if magic == 0xCAFEBABE else 32
        for i in range(n):
            off = 8 + i * size
            if magic == 0xCAFEBABE:
                _, _, o, s, _ = struct.unpack(">iiIII", data[off:off + 20])
            else:
                _, _, o, s, _, _ = struct.unpack(">iiQQII", data[off:off + 32])
            out.append(data[o:o + s])
        return out
    return [data]


def code_signature_blobs(binary: Path) -> list[dict[int, bytes]]:
    """For each Mach-O slice: {blob magic: blob bytes} of its embedded code signature ({} if unsigned)."""
    result = []
    for m in _slices(binary.read_bytes()):
        magic = struct.unpack("<I", m[:4])[0]
        if magic not in (0xFEEDFACF, 0xFEEDFACE):
            raise SignError(f"{binary.name}: not a Mach-O file")
        hdr = 32 if magic == 0xFEEDFACF else 28
        ncmds = struct.unpack("<I", m[16:20])[0]
        pos = hdr
        blobs: dict[int, bytes] = {}
        for _ in range(ncmds):
            cmd, size = struct.unpack("<II", m[pos:pos + 8])
            if cmd == LC_CODE_SIGNATURE:
                dataoff, datasize = struct.unpack("<II", m[pos + 8:pos + 16])
                sb = m[dataoff:dataoff + datasize]
                smagic, _, count = struct.unpack(">III", sb[:12])
                if smagic != CSMAGIC_EMBEDDED_SIGNATURE:
                    raise SignError(f"{binary.name}: bad code signature superblob")
                for i in range(count):
                    _, off = struct.unpack(">II", sb[12 + 8 * i:20 + 8 * i])
                    bmagic, blen = struct.unpack(">II", sb[off:off + 8])
                    blobs[bmagic] = sb[off:off + blen]
            pos += size
        result.append(blobs)
    return result


def sealed_problems(bundle: Path, sealed: dict[str, bytes]) -> list[str]:
    """Each file (path relative to the bundle) must hold exactly these bytes and be listed with their SHA-256
    in the signature's sealed resources (CodeResources `files2`); otherwise iOS refuses the install."""
    problems = []
    try:
        files2 = plistlib.loads((bundle / "_CodeSignature" / "CodeResources").read_bytes()).get("files2") or {}
    except (OSError, plistlib.InvalidFileException, ValueError):
        files2 = {}
    for rel, data in sealed.items():
        entry = files2.get(rel)
        digest = entry.get("hash2") if isinstance(entry, dict) else None
        f = bundle / rel
        if not f.is_file() or f.is_symlink() or f.read_bytes() != data:
            problems.append(f"{bundle.name}: {rel} is missing or changed")
        elif digest != hashlib.sha256(data).digest():
            problems.append(f"{bundle.name}: {rel} is not sealed by the signature")
    return problems


def verify_bundle(bundle: Path, expected_entitlements: dict, profile: bytes,
                  sealed: dict[str, bytes] | None = None) -> list[str]:
    """Structural checks of a signed bundle. Returns a list of problems (empty = OK).
    `sealed`: files that must be covered by the signature (see `sealed_problems`)."""
    problems = []
    emb = bundle / "embedded.mobileprovision"
    if not emb.exists():
        problems.append(f"{bundle.name}: embedded.mobileprovision missing")
    elif emb.read_bytes() != profile:
        problems.append(f"{bundle.name}: embedded.mobileprovision is not the new profile")
    if not (bundle / "_CodeSignature" / "CodeResources").exists():
        problems.append(f"{bundle.name}: _CodeSignature/CodeResources missing")
    elif sealed:
        problems += sealed_problems(bundle, sealed)
    with open(bundle / "Info.plist", "rb") as f:
        exe = bundle / plistlib.load(f)["CFBundleExecutable"]
    for i, blobs in enumerate(code_signature_blobs(exe)):
        if CSMAGIC_BLOBWRAPPER not in blobs or len(blobs[CSMAGIC_BLOBWRAPPER]) <= 8:
            problems.append(f"{exe.name}[{i}]: no CMS signature")
        ent = blobs.get(CSMAGIC_EMBEDDED_ENTITLEMENTS)
        if ent is None:
            problems.append(f"{exe.name}[{i}]: no entitlements")
            continue
        got = plistlib.loads(ent[8:])
        if got != expected_entitlements:
            problems.append(f"{exe.name}[{i}]: entitlements differ: {got} != {expected_entitlements}")
    return problems
