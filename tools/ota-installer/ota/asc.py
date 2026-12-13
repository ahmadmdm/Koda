"""App Store Connect API client (devices, bundle ids, certificates, profiles).

Docs: https://developer.apple.com/documentation/appstoreconnectapi
"""
from __future__ import annotations

import base64
import logging
import time
from dataclasses import dataclass
from typing import Any, Iterator

import httpx
import jwt

log = logging.getLogger("ota.asc")

API = "https://api.appstoreconnect.apple.com"
AUDIENCE = "appstoreconnect-v1"
TOKEN_LIFETIME = 15 * 60  # Apple rejects tokens that live longer than 20 minutes
MAX_RETRY_AFTER = 120.0   # seconds; a huge Retry-After from Apple must not stall a build for hours
IOS_DEVICE_CLASSES = {"IPHONE", "IPAD", "IPOD"}


class ASCError(Exception):
    """An App Store Connect error with a message fit for the admin page."""

    def __init__(self, status: int, message: str, code: str = "", errors: list | None = None):
        super().__init__(message)
        self.status = status
        self.code = code
        self.errors = errors or []

    @classmethod
    def from_response(cls, r: httpx.Response, action: str) -> "ASCError":
        errors: list = []
        try:
            errors = r.json().get("errors", [])
        except Exception:
            pass
        parts = [f"{e.get('title', '')}: {e.get('detail', '')}".strip(": ") for e in errors]
        detail = " | ".join(p for p in parts if p) or r.text[:300]
        hint = {
            401: "the API key, key id or issuer id is wrong, or the key was revoked",
            403: "the API key's role does not allow this (use an Admin or App Manager key)",
            404: "not found",
            409: "conflict",
            429: "rate limited by Apple; try again in a few minutes",
        }.get(r.status_code, "")
        msg = f"App Store Connect: {action} failed (HTTP {r.status_code}{', ' + hint if hint else ''}): {detail}"
        code = errors[0].get("code", "") if errors else ""
        return cls(r.status_code, msg, code, errors)


def make_token(issuer_id: str, key_id: str, private_key_pem: bytes | str, now: int | None = None,
               lifetime: int = TOKEN_LIFETIME) -> str:
    if lifetime > 20 * 60:
        raise ValueError("App Store Connect tokens may live at most 20 minutes")
    iat = int(time.time() if now is None else now)
    payload = {"iss": issuer_id, "iat": iat, "exp": iat + lifetime, "aud": AUDIENCE}
    return jwt.encode(payload, private_key_pem, algorithm="ES256", headers={"kid": key_id, "typ": "JWT"})


@dataclass
class Profile:
    id: str
    name: str
    bundle_id: str
    content: bytes          # the .mobileprovision (CMS-signed plist)
    expires: str = ""


class ASCClient:
    def __init__(self, issuer_id: str, key_id: str, private_key_pem: bytes, *,
                 transport: httpx.BaseTransport | None = None, sleep=time.sleep, max_retries: int = 4):
        self.issuer_id = issuer_id
        self.key_id = key_id
        self._key = private_key_pem
        self._token: str | None = None
        self._token_exp = 0.0
        self._sleep = sleep
        self.max_retries = max_retries
        self.http = httpx.Client(base_url=API, timeout=60, transport=transport,
                                 headers={"User-Agent": "ota-installer"})

    # --- plumbing -------------------------------------------------------------------------------
    def _auth(self) -> str:
        if not self._token or time.time() > self._token_exp - 120:
            self._token = make_token(self.issuer_id, self.key_id, self._key)
            self._token_exp = time.time() + TOKEN_LIFETIME
        return self._token

    def request(self, method: str, url: str, action: str, *, ok=(200, 201, 204), **kw) -> httpx.Response:
        attempt = 0
        while True:
            attempt += 1
            try:
                r = self.http.request(method, url, headers={"Authorization": f"Bearer {self._auth()}"}, **kw)
            except httpx.TransportError as e:
                if attempt > self.max_retries:
                    raise ASCError(0, f"App Store Connect: {action} failed: network error: {e}") from e
                self._sleep(min(2 ** attempt, 30))
                continue
            if r.status_code in ok:
                return r
            if r.status_code == 401 and attempt == 1:
                self._token = None  # clock skew / expired token: retry once with a fresh one
                continue
            if (r.status_code == 429 or r.status_code >= 500) and attempt <= self.max_retries:
                retry_after = (r.headers.get("Retry-After") or "").strip()
                delay = (min(float(retry_after), MAX_RETRY_AFTER) if retry_after.isascii() and retry_after.isdigit()
                         else min(5 * 2 ** attempt, 60))
                log.warning("%s: HTTP %s, retrying in %ss", action, r.status_code, delay)
                self._sleep(delay)
                continue
            raise ASCError.from_response(r, action)

    def paginate(self, url: str, action: str, params: dict | None = None, limit: int | None = 200) -> Iterator[dict]:
        params = dict(params or {})
        if limit:  # some relationship endpoints reject `limit`
            params.setdefault("limit", limit)
        r = self.request("GET", url, action, params=params)
        while True:
            body = r.json()
            yield from body.get("data", [])
            nxt = body.get("links", {}).get("next")
            if not nxt:
                return
            r = self.request("GET", nxt, action)  # absolute URL with cursor

    # --- devices --------------------------------------------------------------------------------
    def list_devices(self, **filters) -> list[dict]:
        params = {f"filter[{k}]": v for k, v in filters.items()}
        return list(self.paginate("/v1/devices", "list devices", params))

    def find_device(self, udid: str) -> dict | None:
        for d in self.list_devices(udid=udid):
            if d["attributes"].get("udid", "").lower() == udid.lower():
                return d
        return None

    def register_device(self, name: str, udid: str) -> dict:
        """Register an iOS device; if it exists already, return it (re-enabled if disabled)."""
        body = {"data": {"type": "devices", "attributes": {"name": name[:50], "udid": udid, "platform": "IOS"}}}
        try:
            return self.request("POST", "/v1/devices", "register device", json=body, ok=(201,)).json()["data"]
        except ASCError as e:
            if e.status != 409:
                raise
            existing = self.find_device(udid)
            if existing is None:
                # 409 for a device that is not there: invalid UDID or the yearly limit is used up
                raise ASCError(409, f"{e} (the UDID may be invalid, or the 100-device limit for this "
                                    "membership year is reached)", e.code, e.errors) from e
            if existing["attributes"].get("status") != "ENABLED":
                existing = self.enable_device(existing["id"])
            return existing

    def enable_device(self, device_id: str) -> dict:
        body = {"data": {"type": "devices", "id": device_id, "attributes": {"status": "ENABLED"}}}
        return self.request("PATCH", f"/v1/devices/{device_id}", "enable device", json=body).json()["data"]

    def enabled_ios_devices(self) -> list[dict]:
        return [d for d in self.list_devices(platform="IOS", status="ENABLED")
                if d["attributes"].get("deviceClass") in IOS_DEVICE_CLASSES]

    def device_counts(self) -> dict[str, int]:
        """Devices per class (enabled and disabled both count toward the yearly limit)."""
        counts: dict[str, int] = {}
        for d in self.list_devices(platform="IOS"):
            c = d["attributes"].get("deviceClass", "OTHER")
            counts[c] = counts.get(c, 0) + 1
        return counts

    # --- bundle ids -----------------------------------------------------------------------------
    def find_bundle_id(self, identifier: str) -> dict:
        # filter[identifier] also matches longer identifiers, so compare exactly
        for b in self.paginate("/v1/bundleIds", "find bundle id", {"filter[identifier]": identifier}):
            a = b["attributes"]
            if a.get("identifier") == identifier and a.get("platform") in ("IOS", "UNIVERSAL"):
                return b
        raise ASCError(404, f"App Store Connect: bundle id {identifier} is not registered in the developer "
                            "account. Build the app once in Xcode with automatic signing (scripts/build-ipa.sh) "
                            "so Xcode registers it with its capabilities.")

    # --- certificates ---------------------------------------------------------------------------
    def get_certificate(self, cert_id: str) -> dict | None:
        try:
            return self.request("GET", f"/v1/certificates/{cert_id}", "get certificate").json()["data"]
        except ASCError as e:
            if e.status == 404:
                return None
            raise

    def capabilities(self, bundle_id_resource: str) -> list[str]:
        return sorted(c["attributes"].get("capabilityType", "?") for c in self.paginate(
            f"/v1/bundleIds/{bundle_id_resource}/bundleIdCapabilities", "list capabilities", limit=None))

    def list_certificates(self, certificate_type: str = "DISTRIBUTION") -> list[dict]:
        return list(self.paginate("/v1/certificates", "list certificates",
                                  {"filter[certificateType]": certificate_type}))

    def create_certificate(self, csr_pem: str, certificate_type: str = "DISTRIBUTION") -> dict:
        body = {"data": {"type": "certificates",
                         "attributes": {"csrContent": csr_pem, "certificateType": certificate_type}}}
        try:
            return self.request("POST", "/v1/certificates", "create distribution certificate",
                                json=body, ok=(201,)).json()["data"]
        except ASCError as e:
            if e.status == 409:
                raise ASCError(409, f"{e} -- the account probably has the maximum number of distribution "
                                    "certificates. Revoke an unused one at developer.apple.com > Certificates, "
                                    "then retry.", e.code, e.errors) from e
            raise

    # --- profiles -------------------------------------------------------------------------------
    def create_adhoc_profile(self, name: str, bundle_id_resource: str, certificate_id: str,
                             device_ids: list[str]) -> Profile:
        if not device_ids:
            raise ASCError(0, "No enabled iPhone/iPad devices: an Ad Hoc profile needs at least one device.")
        body = {"data": {
            "type": "profiles",
            "attributes": {"name": name, "profileType": "IOS_APP_ADHOC"},
            "relationships": {
                "bundleId": {"data": {"type": "bundleIds", "id": bundle_id_resource}},
                "certificates": {"data": [{"type": "certificates", "id": certificate_id}]},
                "devices": {"data": [{"type": "devices", "id": i} for i in device_ids]},
            },
        }}
        try:
            data = self.request("POST", "/v1/profiles", f"create profile {name}", json=body, ok=(201,)).json()["data"]
        except ASCError as e:
            if e.status == 409:
                raise ASCError(409, f"{e} -- check that the name is unique and the bundle id, certificate "
                                    "and devices are valid.", e.code, e.errors) from e
            raise
        a = data["attributes"]
        return Profile(id=data["id"], name=a["name"], bundle_id="", content=base64.b64decode(a["profileContent"]),
                       expires=a.get("expirationDate", ""))

    def list_profiles(self, name_prefix: str) -> list[dict]:
        return [p for p in self.paginate("/v1/profiles", "list profiles", {"filter[profileType]": "IOS_APP_ADHOC"})
                if p["attributes"].get("name", "").startswith(name_prefix)]

    def delete_profile(self, profile_id: str) -> None:
        self.request("DELETE", f"/v1/profiles/{profile_id}", "delete profile", ok=(204, 404))


def load_client(settings) -> Any:
    """Real client from settings, or the simulated one in fake mode."""
    if settings.fake_apple:
        from .fake_apple import FakeASC
        return FakeASC(settings)
    if not settings.asc_configured:
        raise ASCError(0, "App Store Connect API key is not configured (ASC_ISSUER_ID, ASC_KEY_ID, ASC_KEY_PATH).")
    return ASCClient(settings.asc_issuer_id, settings.asc_key_id, settings.asc_key_path.read_bytes())
