"""A simulated App Store Connect, for local runs and tests (OTA_FAKE_APPLE=1). Never talks to Apple.

It issues certificates from a throwaway local CA and builds profiles shaped like Apple's Ad Hoc
profiles (CMS-signed plist with Entitlements, ProvisionedDevices, DeveloperCertificates).
Apps signed with these will NOT install on a real device.
"""
from __future__ import annotations

import base64
import datetime as dt
import json
import os
import plistlib
import threading
import uuid
from pathlib import Path

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import rsa
from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID

from . import cms
from .asc import IOS_DEVICE_CLASSES, ASCError, Profile


def make_ca(path: Path) -> tuple[x509.Certificate, rsa.RSAPrivateKey]:
    if path.exists():
        d = json.loads(path.read_text())
        return (x509.load_pem_x509_certificate(d["cert"].encode()),
                serialization.load_pem_private_key(d["key"].encode(), None))
    key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, "Fake Apple WWDR CA (testing only)")])
    now = dt.datetime.now(dt.timezone.utc)
    cert = (x509.CertificateBuilder().subject_name(name).issuer_name(name).public_key(key.public_key())
            .serial_number(x509.random_serial_number()).not_valid_before(now - dt.timedelta(days=1))
            .not_valid_after(now + dt.timedelta(days=3650))
            .add_extension(x509.BasicConstraints(ca=True, path_length=None), critical=True)
            .sign(key, hashes.SHA256()))
    path.write_text(json.dumps({
        "cert": cert.public_bytes(serialization.Encoding.PEM).decode(),
        "key": key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                 serialization.NoEncryption()).decode()}))
    os.chmod(path, 0o600)
    return cert, key


class FakeASC:
    def __init__(self, settings, state_dir: Path | None = None):
        self.team_id = settings.app_config["team_id"]
        self.bundles = {b["bundle_id"]: b for b in settings.app_config["bundles"]}
        self.dir = state_dir or settings.data_dir / "fake_apple"
        self.dir.mkdir(parents=True, exist_ok=True)
        self.state_f = self.dir / "state.json"
        self.lock = threading.Lock()
        self.ca_cert, self.ca_key = make_ca(self.dir / "ca.json")

    def _load(self) -> dict:
        if self.state_f.exists():
            return json.loads(self.state_f.read_text())
        return {"devices": [], "certs": {}, "profiles": []}

    def _save(self, s: dict) -> None:
        self.state_f.write_text(json.dumps(s))

    # devices
    def register_device(self, name: str, udid: str) -> dict:
        with self.lock:
            s = self._load()
            for d in s["devices"]:
                if d["attributes"]["udid"].lower() == udid.lower():
                    d["attributes"]["status"] = "ENABLED"
                    self._save(s)
                    return d
            d = {"id": uuid.uuid4().hex[:10].upper(), "type": "devices",
                 "attributes": {"name": name, "udid": udid, "platform": "IOS", "status": "ENABLED",
                                "deviceClass": "IPHONE"}}
            s["devices"].append(d)
            self._save(s)
            return d

    def enabled_ios_devices(self) -> list[dict]:
        return [d for d in self._load()["devices"]
                if d["attributes"]["status"] == "ENABLED" and d["attributes"]["deviceClass"] in IOS_DEVICE_CLASSES]

    def device_counts(self) -> dict[str, int]:
        counts: dict[str, int] = {}
        for d in self._load()["devices"]:
            c = d["attributes"]["deviceClass"]
            counts[c] = counts.get(c, 0) + 1
        return counts

    # bundle ids
    def find_bundle_id(self, identifier: str) -> dict:
        if identifier not in self.bundles:
            raise ASCError(404, f"(fake) bundle id {identifier} is not registered")
        return {"id": "BID" + identifier.replace(".", "_").upper(), "attributes": {"identifier": identifier}}

    # certificates
    def issuer_chain_pem(self) -> bytes:
        return self.ca_cert.public_bytes(serialization.Encoding.PEM)

    def get_certificate(self, cert_id: str) -> dict | None:
        return self._load()["certs"].get(cert_id)

    def create_certificate(self, csr_pem: str, certificate_type: str = "DISTRIBUTION") -> dict:
        csr = x509.load_pem_x509_csr(csr_pem.encode())
        now = dt.datetime.now(dt.timezone.utc)
        subject = x509.Name([
            x509.NameAttribute(NameOID.USER_ID, self.team_id),
            x509.NameAttribute(NameOID.COMMON_NAME, f"Apple Distribution: Fake Test ({self.team_id})"),
            x509.NameAttribute(NameOID.ORGANIZATIONAL_UNIT_NAME, self.team_id),
            x509.NameAttribute(NameOID.ORGANIZATION_NAME, "Fake Test"),
            x509.NameAttribute(NameOID.COUNTRY_NAME, "US"),
        ])
        cert = (x509.CertificateBuilder().subject_name(subject).issuer_name(self.ca_cert.subject)
                .public_key(csr.public_key()).serial_number(x509.random_serial_number())
                .not_valid_before(now - dt.timedelta(minutes=5)).not_valid_after(now + dt.timedelta(days=365))
                .add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.CODE_SIGNING]), critical=True)
                .add_extension(x509.KeyUsage(True, False, False, False, False, False, False, False, False),
                               critical=True)
                .sign(self.ca_key, hashes.SHA256()))
        der = cert.public_bytes(serialization.Encoding.DER)
        cid = uuid.uuid4().hex[:10].upper()
        data = {"id": cid, "type": "certificates", "attributes": {
            "name": "Apple Distribution: Fake Test", "certificateType": certificate_type,
            "certificateContent": base64.b64encode(der).decode()}}
        with self.lock:
            s = self._load()
            s["certs"][cid] = data
            self._save(s)
        return data

    # profiles
    def profile_entitlements(self, bundle_id: str) -> dict:
        """Like Apple's Ad Hoc profile: base keys + the App ID's capabilities (here: what it declares)."""
        ents = {
            "application-identifier": f"{self.team_id}.{bundle_id}",
            "com.apple.developer.team-identifier": self.team_id,
            "get-task-allow": False,
            "keychain-access-groups": [f"{self.team_id}.*", "com.apple.token"],
        }
        ents.update(self.bundles[bundle_id]["declared_entitlements"])
        return ents

    def create_adhoc_profile(self, name: str, bundle_id_resource: str, certificate_id: str,
                             device_ids: list[str]) -> Profile:
        if not device_ids:
            raise ASCError(0, "No enabled iPhone/iPad devices: an Ad Hoc profile needs at least one device.")
        s = self._load()
        bundle_id = next(b for b in self.bundles if self.find_bundle_id(b)["id"] == bundle_id_resource)
        cert_der = base64.b64decode(s["certs"][certificate_id]["attributes"]["certificateContent"])
        udids = [d["attributes"]["udid"] for d in s["devices"] if d["id"] in device_ids]
        now = dt.datetime.now(dt.timezone.utc).replace(microsecond=0)
        pid = uuid.uuid4().hex[:10].upper()
        body = {
            "AppIDName": f"Fake {bundle_id}", "ApplicationIdentifierPrefix": [self.team_id],
            "CreationDate": now.replace(tzinfo=None), "ExpirationDate": (now + dt.timedelta(days=365)).replace(tzinfo=None),
            "DeveloperCertificates": [cert_der], "Entitlements": self.profile_entitlements(bundle_id),
            "Name": name, "Platform": ["iOS"], "ProvisionedDevices": udids, "TeamIdentifier": [self.team_id],
            "TeamName": "Fake Test", "TimeToLive": 365, "UUID": str(uuid.uuid4()), "Version": 1,
        }
        ca_pem = self.ca_cert.public_bytes(serialization.Encoding.PEM)
        ca_key_pem = self.ca_key.private_bytes(serialization.Encoding.PEM, serialization.PrivateFormat.PKCS8,
                                               serialization.NoEncryption())
        content = cms.sign_der(plistlib.dumps(body), ca_pem, ca_key_pem)
        with self.lock:
            s = self._load()
            s["profiles"].append({"id": pid, "attributes": {
                "name": name, "profileType": "IOS_APP_ADHOC", "profileState": "ACTIVE",
                "expirationDate": (now + dt.timedelta(days=365)).isoformat()}})
            self._save(s)
        return Profile(id=pid, name=name, bundle_id=bundle_id, content=content,
                       expires=(now + dt.timedelta(days=365)).isoformat())

    def list_profiles(self, name_prefix: str) -> list[dict]:
        return [p for p in self._load()["profiles"] if p["attributes"]["name"].startswith(name_prefix)]

    def delete_profile(self, profile_id: str) -> None:
        with self.lock:
            s = self._load()
            s["profiles"] = [p for p in s["profiles"] if p["id"] != profile_id]
            self._save(s)
