import plistlib
import shutil
import subprocess

import pytest
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.serialization import pkcs7

from conftest import self_signed
from ota import cms, mobileconfig

DEVICE_PLIST = plistlib.dumps({
    "UDID": "00008110-001A2B3C4D5E801E", "PRODUCT": "iPhone16,2", "VERSION": "23B85",
    "DEVICE_NAME": "آيفون سارة", "CHALLENGE": "tok123",
})


def test_mobileconfig_shape():
    p = plistlib.loads(mobileconfig.build("https://ota.example.test", "tok123"))
    assert p["PayloadType"] == "Profile Service"
    c = p["PayloadContent"]
    assert c["URL"] == "https://ota.example.test/enroll?token=tok123"
    assert c["DeviceAttributes"] == ["UDID", "PRODUCT", "VERSION", "DEVICE_NAME"]
    assert "IMEI" not in c["DeviceAttributes"] and "SERIAL" not in c["DeviceAttributes"]
    assert c["Challenge"] == "tok123"


def test_mobileconfig_signed_with_tls_cert(tmp_path):
    cert_pem, key_pem, _, _ = self_signed("ota.example.test")
    (tmp_path / "c.pem").write_bytes(cert_pem)
    (tmp_path / "k.pem").write_bytes(key_pem)
    data = mobileconfig.build("https://h", "t")
    signed, ok = mobileconfig.maybe_sign(data, tmp_path / "c.pem", tmp_path / "k.pem")
    assert ok and signed[:1] == b"\x30"
    assert cms.signed_content(signed) == data
    if shutil.which("openssl"):  # same result as `openssl smime -verify -noverify`
        (tmp_path / "s.der").write_bytes(signed)
        out = subprocess.run(["openssl", "smime", "-verify", "-noverify", "-inform", "DER", "-in",
                              str(tmp_path / "s.der")], capture_output=True)
        assert out.stdout == data


def test_mobileconfig_unsigned_when_no_cert(tmp_path):
    data = mobileconfig.build("https://h", "t")
    assert mobileconfig.maybe_sign(data, tmp_path / "missing.pem", None) == (data, False)


def test_parse_device_response_pkcs7_der():
    _, _, cert, key = self_signed("Fake Device")
    der = (pkcs7.PKCS7SignatureBuilder().set_data(DEVICE_PLIST).add_signer(cert, key, hashes.SHA256())
           .sign(serialization.Encoding.DER, [pkcs7.PKCS7Options.Binary]))
    d = mobileconfig.parse_device_response(der)
    assert d == {"udid": "00008110-001A2B3C4D5E801E", "product": "iPhone16,2", "version": "23B85",
                 "device_name": "آيفون سارة", "challenge": "tok123"}


@pytest.mark.skipif(not shutil.which("openssl"), reason="openssl not installed")
def test_parse_device_response_openssl_ber(tmp_path):
    """openssl/LibreSSL emit BER with indefinite lengths, like some real device responses."""
    cert_pem, key_pem, _, _ = self_signed("Fake Device")
    for name, data in (("c.pem", cert_pem), ("k.pem", key_pem), ("p.plist", DEVICE_PLIST)):
        (tmp_path / name).write_bytes(data)
    subprocess.run(["openssl", "smime", "-sign", "-binary", "-nodetach", "-outform", "DER", "-in", str(tmp_path / "p.plist"),
                    "-signer", str(tmp_path / "c.pem"), "-inkey", str(tmp_path / "k.pem"), "-out", str(tmp_path / "o.der")],
                   check=True)
    d = mobileconfig.parse_device_response((tmp_path / "o.der").read_bytes())
    assert d["udid"] == "00008110-001A2B3C4D5E801E"


def test_parse_device_response_rejects_garbage():
    with pytest.raises(ValueError):
        mobileconfig.parse_device_response(b"not a plist")
    with pytest.raises(ValueError):
        mobileconfig.parse_device_response(plistlib.dumps({"UDID": "../../etc"}))


def test_cms_rejects_non_signed_data():
    with pytest.raises(cms.CMSError):
        cms.signed_content(b"\x30\x03\x02\x01\x01")
