import base64
import json

import httpx
import jwt
import pytest

from ota.asc import ASCClient, ASCError, make_token


def test_jwt_claims_and_headers(ec_key_pem):
    key, pem = ec_key_pem
    tok = make_token("issuer-uuid", "KEY123", pem, now=1_700_000_000)
    hdr = jwt.get_unverified_header(tok)
    assert hdr == {"alg": "ES256", "kid": "KEY123", "typ": "JWT"}
    claims = jwt.decode(tok, key.public_key(), algorithms=["ES256"], audience="appstoreconnect-v1",
                        options={"verify_exp": False})
    assert claims["iss"] == "issuer-uuid"
    assert claims["aud"] == "appstoreconnect-v1"
    assert claims["iat"] == 1_700_000_000
    assert 0 < claims["exp"] - claims["iat"] <= 20 * 60


def test_jwt_refuses_long_lifetime(ec_key_pem):
    with pytest.raises(ValueError):
        make_token("i", "k", ec_key_pem[1], lifetime=21 * 60)


class FakeAPI:
    """Records requests; routes to handlers keyed by (method, path)."""

    def __init__(self, routes):
        self.routes = routes
        self.calls = []

    def __call__(self, request: httpx.Request) -> httpx.Response:
        self.calls.append(request)
        assert request.headers["authorization"].startswith("Bearer ")
        h = self.routes[(request.method, request.url.path)]
        return h(request) if callable(h) else h.pop(0)(request) if isinstance(h, list) else h


def client(api, ec_key_pem):
    return ASCClient("iss", "kid", ec_key_pem[1], transport=httpx.MockTransport(api), sleep=lambda s: None)


def dev(i, udid, status="ENABLED", cls="IPHONE"):
    return {"type": "devices", "id": i, "attributes": {"udid": udid, "status": status, "deviceClass": cls,
                                                       "platform": "IOS", "name": f"d{i}"}}


def test_pagination_follows_next_links(ec_key_pem):
    def devices(req):
        cursor = req.url.params.get("cursor")
        if cursor is None:
            assert req.url.params["limit"] == "200"
            assert req.url.params["filter[status]"] == "ENABLED"
            return httpx.Response(200, json={"data": [dev("1", "A"), dev("2", "B", cls="APPLE_WATCH")],
                                             "links": {"next": "https://api.appstoreconnect.apple.com/v1/devices?cursor=2&limit=200"}})
        return httpx.Response(200, json={"data": [dev("3", "C", cls="IPAD")], "links": {}})

    api = FakeAPI({("GET", "/v1/devices"): devices})
    out = client(api, ec_key_pem).enabled_ios_devices()
    assert [d["id"] for d in out] == ["1", "3"]  # watch filtered out
    assert len(api.calls) == 2


def test_register_device_409_finds_and_enables_existing(ec_key_pem):
    patched = {}

    def patch(req):
        patched.update(json.loads(req.content))
        return httpx.Response(200, json={"data": dev("77", "UDID-1")})

    api = FakeAPI({
        ("POST", "/v1/devices"): httpx.Response(409, json={"errors": [{"status": "409", "code": "ENTITY_ERROR",
                                                                        "title": "dup", "detail": "exists"}]}),
        ("GET", "/v1/devices"): lambda r: httpx.Response(200, json={"data": [dev("77", "udid-1", "DISABLED")]}),
        ("PATCH", "/v1/devices/77"): patch,
    })
    d = client(api, ec_key_pem).register_device("A! Phone", "UDID-1")
    assert d["id"] == "77"
    assert patched["data"]["attributes"]["status"] == "ENABLED"
    post = json.loads(api.calls[0].content)
    assert post["data"]["attributes"] == {"name": "A! Phone", "udid": "UDID-1", "platform": "IOS"}


def test_register_device_409_not_found_is_clear_error(ec_key_pem):
    api = FakeAPI({
        ("POST", "/v1/devices"): httpx.Response(409, json={"errors": [{"title": "Invalid", "detail": "bad udid"}]}),
        ("GET", "/v1/devices"): httpx.Response(200, json={"data": []}),
    })
    with pytest.raises(ASCError) as e:
        client(api, ec_key_pem).register_device("x", "NOPE")
    assert e.value.status == 409 and "100-device" in str(e.value)


def test_rate_limit_retries_with_retry_after(ec_key_pem):
    sleeps = []
    responses = [lambda r: httpx.Response(429, headers={"Retry-After": "7"}, json={"errors": []}),
                 lambda r: httpx.Response(200, json={"data": [], "links": {}})]
    api = FakeAPI({("GET", "/v1/devices"): responses})
    c = ASCClient("iss", "kid", ec_key_pem[1], transport=httpx.MockTransport(api), sleep=sleeps.append)
    assert c.list_devices() == []
    assert sleeps == [7.0]


def test_errors_have_readable_messages(ec_key_pem):
    api = FakeAPI({("GET", "/v1/devices"): httpx.Response(
        403, json={"errors": [{"title": "Forbidden", "detail": "role not allowed"}]})})
    with pytest.raises(ASCError) as e:
        client(api, ec_key_pem).list_devices()
    assert "HTTP 403" in str(e.value) and "role not allowed" in str(e.value) and "Admin" in str(e.value)


def test_find_bundle_id_exact_match(ec_key_pem):
    data = [{"id": "W", "attributes": {"identifier": "com.koda.ios.t45n44.widget", "platform": "IOS"}},
            {"id": "A", "attributes": {"identifier": "com.koda.ios.t45n44", "platform": "UNIVERSAL"}}]
    api = FakeAPI({("GET", "/v1/bundleIds"): httpx.Response(200, json={"data": data})})
    assert client(api, ec_key_pem).find_bundle_id("com.koda.ios.t45n44")["id"] == "A"
    api2 = FakeAPI({("GET", "/v1/bundleIds"): httpx.Response(200, json={"data": data[:1]})})
    with pytest.raises(ASCError):
        client(api2, ec_key_pem).find_bundle_id("com.koda.ios.t45n44")


def test_create_profile_request_shape(ec_key_pem):
    sent = {}

    def create(req):
        sent.update(json.loads(req.content))
        return httpx.Response(201, json={"data": {"id": "P1", "attributes": {
            "name": "A! OTA x", "profileContent": base64.b64encode(b"PROFILE").decode(),
            "expirationDate": "2027-12-01T00:00:00.000+00:00"}}})

    api = FakeAPI({("POST", "/v1/profiles"): create})
    p = client(api, ec_key_pem).create_adhoc_profile("A! OTA x", "BID", "CERT", ["D1", "D2"])
    assert p.content == b"PROFILE" and p.id == "P1"
    d = sent["data"]
    assert d["attributes"] == {"name": "A! OTA x", "profileType": "IOS_APP_ADHOC"}
    assert d["relationships"]["bundleId"]["data"] == {"type": "bundleIds", "id": "BID"}
    assert d["relationships"]["certificates"]["data"] == [{"type": "certificates", "id": "CERT"}]
    assert [x["id"] for x in d["relationships"]["devices"]["data"]] == ["D1", "D2"]


def test_create_profile_409_and_cert_409(ec_key_pem):
    err = httpx.Response(409, json={"errors": [{"title": "conflict", "detail": "dup"}]})
    api = FakeAPI({("POST", "/v1/profiles"): err, ("POST", "/v1/certificates"): err})
    c = client(api, ec_key_pem)
    with pytest.raises(ASCError, match="unique"):
        c.create_adhoc_profile("n", "b", "c", ["d"])
    with pytest.raises(ASCError, match="maximum number of distribution"):
        c.create_certificate("CSR")


def test_profile_needs_devices(ec_key_pem):
    with pytest.raises(ASCError):
        client(FakeAPI({}), ec_key_pem).create_adhoc_profile("n", "b", "c", [])


def test_list_profiles_filters_prefix_and_delete(ec_key_pem):
    data = [{"id": "1", "attributes": {"name": "A! OTA com.x 1"}}, {"id": "2", "attributes": {"name": "Other"}}]
    api = FakeAPI({("GET", "/v1/profiles"): httpx.Response(200, json={"data": data}),
                   ("DELETE", "/v1/profiles/1"): httpx.Response(204)})
    c = client(api, ec_key_pem)
    assert [p["id"] for p in c.list_profiles("A! OTA ")] == ["1"]
    c.delete_profile("1")


def test_capabilities_endpoint_gets_no_limit(ec_key_pem):
    def caps(req):
        assert "limit" not in req.url.params
        return httpx.Response(200, json={"data": [{"attributes": {"capabilityType": "APP_GROUPS"}}]})

    api = FakeAPI({("GET", "/v1/bundleIds/X/bundleIdCapabilities"): caps})
    assert client(api, ec_key_pem).capabilities("X") == ["APP_GROUPS"]


def test_401_retries_once_with_new_token(ec_key_pem):
    responses = [lambda r: httpx.Response(401, json={"errors": []}),
                 lambda r: httpx.Response(200, json={"data": [], "links": {}})]
    api = FakeAPI({("GET", "/v1/devices"): responses})
    assert client(api, ec_key_pem).list_devices() == []
