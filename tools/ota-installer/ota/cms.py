"""Minimal CMS / PKCS#7 helpers.

* `signed_content()` pulls the embedded content out of a SignedData blob (the plist a device
  POSTs after installing the enrollment profile, or a .mobileprovision). The signature is not
  verified: device certificates chain to Apple's device CA and the UDID is not a secret; what
  protects the endpoint is the one-time token in its URL.
* `sign_der()` signs bytes as SignedData with embedded content (= `openssl smime -sign -outform der
  -nodetach`), used for the .mobileconfig with the server's TLS certificate.
"""
from __future__ import annotations

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.serialization import pkcs7

OID_SIGNED_DATA = bytes.fromhex("2a864886f70d010702")  # 1.2.840.113549.1.7.2
MAX_DEPTH = 32  # nesting of indefinite-length / constructed values; real blobs use a handful


class CMSError(ValueError):
    pass


def _read_tlv(buf: bytes, pos: int, end: int) -> tuple[int, int, int, int]:
    """-> (tag, content_start, content_end or -1 for indefinite, next_pos or -1)."""
    if pos >= end:
        raise CMSError("truncated")
    tag = buf[pos]
    pos += 1
    if tag & 0x1F == 0x1F:
        raise CMSError("high tag numbers not supported")
    if pos >= end:
        raise CMSError("truncated length")
    first = buf[pos]
    pos += 1
    if first == 0x80:  # BER indefinite length
        return tag, pos, -1, -1
    if first & 0x80:
        n = first & 0x7F
        if n == 0 or n > 4 or pos + n > end:
            raise CMSError("bad length")
        length = int.from_bytes(buf[pos:pos + n], "big")
        pos += n
    else:
        length = first
    if pos + length > end:
        raise CMSError("length past end")
    return tag, pos, pos + length, pos + length


def _children(buf: bytes, start: int, end: int, indefinite: bool, depth: int = 0) -> list[tuple[int, int, int]]:
    """Children of a constructed value -> [(tag, cstart, cend)]; handles indefinite lengths.

    Malformed input (anything a client can POST to /enroll) raises CMSError, never IndexError or
    RecursionError: an indefinite length without its end-of-contents marker, or absurd nesting.
    """
    if depth > MAX_DEPTH:
        raise CMSError("nested too deeply")
    out = []
    pos = start
    while pos < end:
        if indefinite and buf[pos:pos + 2] == b"\x00\x00":
            return out + [(-1, pos + 2, pos + 2)]  # sentinel: end-of-contents position
        tag, cs, ce, nxt = _read_tlv(buf, pos, end)
        if ce == -1:
            sub = _children(buf, cs, end, True, depth + 1)
            ce = sub[-1][1] - 2
            nxt = sub[-1][1]
        out.append((tag, cs, ce))
        pos = nxt
    if indefinite:
        raise CMSError("indefinite length without end-of-contents")
    return out


def _fields(buf: bytes, item: tuple[int, int, int], need: int, what: str) -> list[tuple[int, int, int]]:
    """The children of `item` (sentinels dropped); CMSError unless there are at least `need`."""
    fields = [c for c in _children(buf, item[1], item[2], False) if c[0] != -1]
    if len(fields) < need:
        raise CMSError(what)
    return fields


def _octets(buf: bytes, tag: int, cs: int, ce: int, depth: int = 0) -> bytes:
    if depth > MAX_DEPTH:
        raise CMSError("nested too deeply")
    if tag == 0x04:
        return buf[cs:ce]
    if tag == 0x24:  # constructed OCTET STRING: concatenate the pieces
        return b"".join(_octets(buf, t, s, e, depth + 1) for t, s, e in _children(buf, cs, ce, False) if t != -1)
    raise CMSError("expected OCTET STRING")


def signed_content(der: bytes) -> bytes:
    """Return the encapsulated content of a CMS SignedData (DER or BER)."""
    end = len(der)
    tag, cs, ce, _ = _read_tlv(der, 0, end)
    if tag != 0x30:
        raise CMSError("not a ContentInfo")
    top = [c for c in _children(der, cs, ce if ce != -1 else end, ce == -1) if c[0] != -1]
    if len(top) < 2 or top[0][0] != 0x06 or der[top[0][1]:top[0][2]] != OID_SIGNED_DATA:
        raise CMSError("not SignedData")
    sd = _fields(der, top[1], 1, "empty [0] content")[0]
    # SignedData ::= SEQUENCE { version, digestAlgorithms SET, encapContentInfo SEQUENCE, ... }
    eci = _fields(der, sd, 3, "truncated SignedData")[2]
    eci_fields = _fields(der, eci, 1, "empty encapContentInfo")
    if len(eci_fields) < 2:
        raise CMSError("detached signature: no content")
    t, s, e = _fields(der, eci_fields[1], 1, "empty eContent")[0]
    return _octets(der, t, s, e)


def sign_der(data: bytes, cert_pem: bytes, key_pem: bytes) -> bytes:
    """Sign `data` with the first certificate in cert_pem; further certificates are added as chain."""
    certs = x509.load_pem_x509_certificates(cert_pem)
    key = serialization.load_pem_private_key(key_pem, password=None)
    builder = pkcs7.PKCS7SignatureBuilder().set_data(data).add_signer(certs[0], key, hashes.SHA256())
    for c in certs[1:]:
        builder = builder.add_certificate(c)
    return builder.sign(serialization.Encoding.DER, [pkcs7.PKCS7Options.Binary])
