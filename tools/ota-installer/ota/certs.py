"""The server's own distribution certificate: RSA key + CSR generated here, issued by Apple via the API.

Files in <data>/signing/ (mode 600): dist.key.pem, dist.cert.pem, dist.json (certificate id, expiry).
The private key never leaves the data directory and is never logged.
"""
from __future__ import annotations

import base64
import datetime as dt
import json
import os
from dataclasses import dataclass
from pathlib import Path

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import rsa
from cryptography.x509.oid import NameOID


@dataclass
class Identity:
    key_path: Path
    cert_path: Path
    cert_id: str
    expires: dt.datetime
    serial_hex: str
    chain_path: Path | None = None  # issuing CA certificates, only for the simulated Apple


def _write_private(path: Path, data: bytes) -> None:
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "wb") as f:
        f.write(data)


def new_key_and_csr(common_name: str = "A! OTA Installer") -> tuple[bytes, str]:
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    csr = (x509.CertificateSigningRequestBuilder()
           .subject_name(x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, common_name)]))
           .sign(key, hashes.SHA256()))
    key_pem = key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                serialization.NoEncryption())
    return key_pem, csr.public_bytes(serialization.Encoding.PEM).decode()


def load(signing_dir: Path) -> Identity | None:
    meta_f = signing_dir / "dist.json"
    key_f, cert_f = signing_dir / "dist.key.pem", signing_dir / "dist.cert.pem"
    if not (meta_f.exists() and key_f.exists() and cert_f.exists()):
        return None
    meta = json.loads(meta_f.read_text())
    cert = x509.load_pem_x509_certificate(cert_f.read_bytes())
    chain_f = signing_dir / "dist.chain.pem"
    return Identity(key_f, cert_f, meta["id"], cert.not_valid_after_utc, format(cert.serial_number, "x"),
                    chain_f if chain_f.exists() else None)


def ensure(asc, signing_dir: Path, log=lambda m: None) -> Identity:
    """Reuse the stored certificate while Apple still has it and it has 14+ days left; else make one."""
    signing_dir.mkdir(parents=True, exist_ok=True)
    ident = load(signing_dir)
    if ident:
        fresh = ident.expires - dt.datetime.now(dt.timezone.utc) > dt.timedelta(days=14)
        if fresh and asc.get_certificate(ident.cert_id) is not None:
            return ident
        log("stored distribution certificate is expired, expiring or revoked; creating a new one")
    pending = signing_dir / "pending.key.pem"
    key_pem, csr_pem = new_key_and_csr()
    _write_private(pending, key_pem)
    data = asc.create_certificate(csr_pem, "DISTRIBUTION")
    der = base64.b64decode(data["attributes"]["certificateContent"])
    cert = x509.load_der_x509_certificate(der)
    _write_private(signing_dir / "dist.cert.pem", cert.public_bytes(serialization.Encoding.PEM))
    os.replace(pending, signing_dir / "dist.key.pem")
    # rcodesign adds Apple's WWDR/Root chain itself for Apple-issued certificates; the simulated
    # Apple's CA has to be handed over explicitly or macOS tools treat the signature as broken.
    chain = getattr(asc, "issuer_chain_pem", None)
    (signing_dir / "dist.chain.pem").unlink(missing_ok=True)
    if chain:
        _write_private(signing_dir / "dist.chain.pem", chain())
    _write_private(signing_dir / "dist.json", json.dumps({
        "id": data["id"], "name": data["attributes"].get("name", ""),
        "expires": cert.not_valid_after_utc.isoformat()}).encode())
    log(f"created distribution certificate {data['id']} (expires {cert.not_valid_after_utc:%Y-%m-%d})")
    return load(signing_dir)
