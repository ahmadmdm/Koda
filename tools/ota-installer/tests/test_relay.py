"""Audio relay (relay.py, relay_web.py) against a simulated YouTube: auth, ids, Range math, chunked upstream
reads, re-resolution, caching, the stream cap."""
import json
from urllib.parse import parse_qs, urlparse

import httpx
import pytest
from fastapi.testclient import TestClient

from ota import relay, web
from ota.relay import CHUNK, parse_range

VID = "kJQP7kiw5Fk"
DATA = bytes((i * 7 + i // 997) % 256 for i in range(2 * CHUNK + 123_457))  # 3 upstream pieces


class FakeYouTube:
    """visitor_id, /player and googlevideo. Each URL refuses ranges over CHUNK bytes, like the real one does for
    big ones; `short` URLs serve only their first CHUNK (403 past it), `dead` ones nothing."""

    def __init__(self):
        self.player_calls: list[str] = []
        self.answers: list[str] = []      # per /player call: "ok", "short", "login", "unplayable", "webm"
        self.default = "ok"
        self.ranges: list[tuple[int, int]] = []
        self.dead: set[str] = set()
        self.n = 0

    def handler(self, request: httpx.Request) -> httpx.Response:
        url = str(request.url)
        if "visitor_id" in url:
            return httpx.Response(200, json={"responseContext": {"visitorData": "Cgt2aXNpdG9y"}})
        if "/player" in url:
            body = json.loads(request.content)
            client = body["context"]["client"]["clientName"]
            self.player_calls.append(client)
            answer = self.answers.pop(0) if self.answers else self.default
            if answer == "login":
                return httpx.Response(200, json={"playabilityStatus": {"status": "LOGIN_REQUIRED",
                                                                       "reason": "Sign in to confirm you're not a bot"}})
            if answer == "unplayable":
                return httpx.Response(200, json={"playabilityStatus": {"status": "UNPLAYABLE",
                                                                       "reason": "This video is unavailable"}})
            self.n += 1
            base = f"https://rr1.googlevideo.test/videoplayback?id={self.n}&c={client}&kind={answer}&expire=9999999999"
            formats = [{"itag": 251, "url": base + "&itag=251", "mimeType": 'audio/webm; codecs="opus"',
                        "contentLength": "999"}]
            if answer != "webm":
                formats.append({"itag": 140, "url": base + "&itag=140", "mimeType": 'audio/mp4; codecs="mp4a.40.2"',
                                "contentLength": str(len(DATA))})
            return httpx.Response(200, json={"playabilityStatus": {"status": "OK"},
                                             "videoDetails": {"lengthSeconds": "282"},
                                             "streamingData": {"adaptiveFormats": formats}})
        if "googlevideo.test" in url:
            q = parse_qs(urlparse(url).query)
            unit, _, spec = request.headers.get("range", "").partition("=")
            if unit != "bytes":
                return httpx.Response(403)
            a, b = (int(x) for x in spec.split("-"))
            b = min(b, len(DATA) - 1)
            if q["id"][0] in self.dead or b - a + 1 > CHUNK or (q["kind"][0] == "short" and b >= CHUNK):
                return httpx.Response(403)
            self.ranges.append((a, b))
            return httpx.Response(206, content=DATA[a:b + 1],
                                  headers={"Content-Range": f"bytes {a}-{b}/{len(DATA)}"})
        return httpx.Response(404)


@pytest.fixture
def yt(monkeypatch):
    monkeypatch.setattr(relay, "RETRY_PAUSE", 0)
    return FakeYouTube()


@pytest.fixture
def rc(settings, yt):
    app = web.create_app(settings, relay_transport=httpx.MockTransport(yt.handler))
    c = TestClient(app, base_url="https://ota.example.test")
    c.app_ref, c.key = app, settings.app_key()
    return c


def audio(c, vid=VID, **headers):
    return c.get(f"/api/relay/audio/{vid}?k={c.key}", headers=headers)


# --- auth and ids ------------------------------------------------------------------------------------
def test_without_or_with_a_wrong_key_is_404_then_429(rc, yt):
    assert rc.get(f"/api/relay/audio/{VID}").status_code == 404
    assert rc.get(f"/api/relay/check/{VID}").status_code == 404
    for _ in range(20):
        assert rc.get(f"/api/relay/check/{VID}?k=wrong").status_code == 404
    assert rc.get(f"/api/relay/check/{VID}", headers={"X-OTA-Key": "wrong"}).status_code == 429
    assert yt.player_calls == []  # nothing reached YouTube


def test_key_in_header_or_query(rc):
    assert rc.get(f"/api/relay/check/{VID}", headers={"X-OTA-Key": rc.key}).json()["ok"] is True
    assert rc.get(f"/api/relay/check/{VID}?k={rc.key}").json()["ok"] is True


@pytest.mark.parametrize("bad", ["short", "kJQP7kiw5F$", "kJQP7kiw5Fkk", "kJQP7kiw5F%20", "..%2F..%2Fetc"])
def test_bad_ids_are_404(rc, yt, bad):
    assert rc.get(f"/api/relay/audio/{bad}?k={rc.key}").status_code == 404
    assert rc.get(f"/api/relay/check/{bad}?k={rc.key}").status_code == 404
    assert yt.player_calls == []


# --- bytes -------------------------------------------------------------------------------------------
def test_whole_file_in_upstream_chunks(rc, yt):
    r = audio(rc)
    assert r.status_code == 200
    assert r.headers["content-type"] == "audio/mp4"
    assert r.headers["accept-ranges"] == "bytes"
    assert int(r.headers["content-length"]) == len(DATA)
    assert r.content == DATA
    # tail probe (resolution) + 3 pieces of at most CHUNK bytes, back to back
    pieces = [x for x in yt.ranges if x != (len(DATA) - 2, len(DATA) - 1)]
    assert pieces == [(0, CHUNK - 1), (CHUNK, 2 * CHUNK - 1), (2 * CHUNK, len(DATA) - 1)]


@pytest.mark.parametrize("header,start,end", [
    ("bytes=0-1", 0, 1),
    ("bytes=100-2200000", 100, 2200000),
    (f"bytes={CHUNK - 5}-{CHUNK + 5}", CHUNK - 5, CHUNK + 5),
    ("bytes=2000000-", 2000000, len(DATA) - 1),
    ("bytes=-500", len(DATA) - 500, len(DATA) - 1),
    (f"bytes=10-{len(DATA) + 1000}", 10, len(DATA) - 1),
])
def test_ranges(rc, header, start, end):
    r = audio(rc, Range=header)
    assert r.status_code == 206
    assert r.headers["content-range"] == f"bytes {start}-{end}/{len(DATA)}"
    assert int(r.headers["content-length"]) == end - start + 1
    assert r.content == DATA[start:end + 1]


def test_unsatisfiable_range(rc):
    r = audio(rc, Range=f"bytes={len(DATA)}-")
    assert r.status_code == 416
    assert r.headers["content-range"] == f"bytes */{len(DATA)}"


def test_head_fetches_no_audio(rc, yt):
    r = rc.head(f"/api/relay/audio/{VID}?k={rc.key}", headers={"Range": "bytes=0-99"})
    assert r.status_code == 206 and r.headers["content-length"] == "100" and r.content == b""
    assert all(b - a <= 1 for a, b in yt.ranges)  # only the resolution's tail probe


def test_parse_range():
    n = 1000
    assert parse_range(None, n) is None
    assert parse_range("bytes=0-", n) == (0, 999)
    assert parse_range("bytes=5-9", n) == (5, 9)
    assert parse_range("bytes=-10", n) == (990, 999)
    assert parse_range("bytes=-5000", n) == (0, 999)
    assert parse_range("bytes=1000-", n) == "unsatisfiable"
    assert parse_range("bytes=-0", n) == "unsatisfiable"
    for ignored in ("items=0-5", "bytes=0-5,10-20", "bytes=a-b", "bytes=9-5", "bytes=-", "bytes=5"):
        assert parse_range(ignored, n) is None, ignored


# --- resolution --------------------------------------------------------------------------------------
def test_check_reports_and_caches(rc, yt):
    body = rc.get(f"/api/relay/check/{VID}?k={rc.key}").json()
    assert body == {"ok": True, "reason": None, "duration": 282.0, "length": len(DATA), "mime": "audio/mp4"}
    calls = len(yt.player_calls)
    assert audio(rc, Range="bytes=0-9").status_code == 206
    assert len(yt.player_calls) == calls  # the cached URL


def test_refusal_is_reported_and_remembered(rc, yt):
    yt.default = "unplayable"
    body = rc.get(f"/api/relay/check/{VID}?k={rc.key}").json()
    assert body == {"ok": False, "reason": "This video is unavailable"}
    calls = len(yt.player_calls)
    assert audio(rc).status_code == 404
    assert len(yt.player_calls) == calls


def test_bot_check_retried_then_not_remembered(rc, yt):
    yt.answers = ["login", "login", "login"]
    assert rc.get(f"/api/relay/check/{VID}?k={rc.key}").json()["ok"] is True
    assert yt.player_calls[:4] == ["VISIONOS", "VISIONOS", "IOS", "VISIONOS"]
    yt.default = "login"
    rc.app_ref.state.relay.cache.clear()
    body = rc.get(f"/api/relay/check/{VID}?k={rc.key}").json()
    assert body["ok"] is False and "bot" in body["reason"]
    assert VID not in rc.app_ref.state.relay.failures  # tried again on the next request


def test_url_that_serves_only_its_start_is_skipped(rc, yt):
    yt.answers = ["short", "ok"]
    r = audio(rc)
    assert r.status_code == 200 and r.content == DATA
    assert len(yt.player_calls) == 2


def test_never_webm(rc, yt):
    yt.default = "webm"
    body = rc.get(f"/api/relay/check/{VID}?k={rc.key}").json()
    assert body["ok"] is False
    assert all("itag=251" not in str(u) for u in yt.ranges)


def test_expired_url_resolved_again_mid_stream(rc, yt):
    assert rc.get(f"/api/relay/check/{VID}?k={rc.key}").json()["ok"]
    first_id = str(yt.n)
    original = yt.handler

    def expire_after_first_piece(request):
        resp = original(request)
        if "googlevideo" in str(request.url) and len(yt.ranges) >= 1:
            yt.dead.add(first_id)
        return resp

    rc.app_ref.state.relay.transport = httpx.MockTransport(expire_after_first_piece)
    rc.app_ref.state.relay._client = None
    r = audio(rc)
    assert r.status_code == 200 and r.content == DATA
    assert yt.n == 2  # resolved once more


def test_stream_cap(rc):
    rc.app_ref.state.relay.max_streams = 0
    assert audio(rc).status_code == 503
    rc.app_ref.state.relay.max_streams = 1
    assert audio(rc).status_code == 200
    assert rc.app_ref.state.relay.active == 0  # the slot came back


def test_resolve_limit_per_network(rc, monkeypatch):
    from ota import relay_web
    ids = [f"{i:011d}" for i in range(relay_web.RESOLVES_PER_HOUR + 1)]
    for vid in ids[:-1]:
        assert rc.get(f"/api/relay/check/{vid}?k={rc.key}").status_code == 200
    assert rc.get(f"/api/relay/check/{ids[-1]}?k={rc.key}").status_code == 429
    assert rc.get(f"/api/relay/check/{ids[0]}?k={rc.key}").status_code == 200  # cached: no YouTube call


def test_key_never_logged():
    from ota.access import redact
    assert redact(f'"GET /api/relay/audio/{VID}?k=SECRETKEY HTTP/1.1" 206') == \
        f'"GET /api/relay/audio/{VID}?k=*** HTTP/1.1" 206'
