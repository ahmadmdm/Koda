import datetime as dt
import sys
from pathlib import Path

import pytest
from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec, rsa
from cryptography.x509.oid import NameOID

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT))

from ota.config import Settings  # noqa: E402

ADMIN_PW = "test-admin-password-123"


def self_signed(cn: str = "Throwaway Test", key=None):
    key = key or rsa.generate_private_key(public_exponent=65537, key_size=2048)
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, cn)])
    now = dt.datetime.now(dt.timezone.utc)
    cert = (x509.CertificateBuilder().subject_name(name).issuer_name(name).public_key(key.public_key())
            .serial_number(x509.random_serial_number()).not_valid_before(now - dt.timedelta(days=1))
            .not_valid_after(now + dt.timedelta(days=30)).sign(key, hashes.SHA256()))
    return (cert.public_bytes(serialization.Encoding.PEM),
            key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                              serialization.NoEncryption()), cert, key)


@pytest.fixture
def ec_key_pem():
    k = ec.generate_private_key(ec.SECP256R1())
    return k, k.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                              serialization.NoEncryption())


@pytest.fixture
def settings(tmp_path):
    s = Settings.from_env({
        "OTA_DATA_DIR": str(tmp_path / "data"),
        "OTA_PUBLIC_HOST": "ota.example.test",
        "ADMIN_PASSWORD": ADMIN_PW,
        "OTA_FAKE_APPLE": "1",
        "OTA_INSECURE_COOKIES": "1",
    })
    s.ensure_dirs()
    return s
