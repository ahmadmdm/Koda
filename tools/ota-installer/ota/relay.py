"""Audio relay for the app: a song YouTube refuses on the phone's own connection, fetched by this server instead.

Some mobile carriers' addresses are geolocated by YouTube in another country (a Saudi 5G connection seen as
Albania), and there some songs answer "This video is unavailable" for every client. The app then asks
`/api/relay/check/<id>` and plays `/api/relay/audio/<id>?k=<app key>` (AVPlayer and the app's playback cache
fetch it with no custom headers, hence the key in the query, like the build downloads in access.py).

Here the server resolves the audio as the app does (visionOS, visionOS with a fresh visitorData, then IOS), keeps
the itag 140 / audio-mp4 (AAC) URL for a few hours, and streams it to the client honouring Range. googlevideo
lets these clients fetch only about the first 2 MB per request (403 beyond), so the upstream is read in ranged
pieces of at most CHUNK bytes. Opus/WebM (251) is never relayed: AVPlayer does not play it reliably.
"""
from __future__ import annotations

import asyncio
import json
import logging
import re
import secrets
import time
from dataclasses import dataclass, field
from typing import AsyncIterator
from urllib.parse import parse_qs, urlparse

import httpx

log = logging.getLogger("ota.relay")

VIDEO_ID = re.compile(r"^[A-Za-z0-9_-]{11}$")
CHUNK = 1024 * 1024            # upstream bytes per request (googlevideo refuses ~2 MB+ for these clients)
URL_TTL = 5 * 3600             # a resolved URL is reused this long (they last ~6 h; never past their `expire`)
FAIL_TTL = 10 * 60             # a refusal is remembered this long (no hammering YouTube for a refused id)
VISITOR_TTL = 6 * 3600
MAX_CACHE = 500                # resolved ids kept (oldest dropped)
MAX_STREAMS = 8                # concurrent relayed responses
MAX_LENGTH = 200 * 1024 ** 2   # an audio file longer than this is not a song (a 10-hour mix): refused

API_KEY = "AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8"
PLAYER_URL = f"https://youtubei.googleapis.com/youtubei/v1/player?key={API_KEY}&prettyPrint=false"
VISITOR_URL = "https://www.youtube.com/youtubei/v1/visitor_id?prettyPrint=false"
BROWSER_UA = ("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) "
              "Chrome/124.0.0.0 Safari/537.36")
WEB_VERSION = "2.20260903.01.00"


@dataclass(frozen=True)
class Client:
    """One /player identity, as in the app's InnerTube.swift. A stream URL is bound to the client that
    resolved it, and googlevideo can refuse a fetch with another client's User-Agent."""
    name: str
    version: str
    id: str
    user_agent: str
    fields: dict = field(default_factory=dict)
    sends_nonce: bool = False


VISIONOS = Client("VISIONOS", "1.02", "101",
                  "com.google.visionos.youtube/1.02(RealityDevice14,1; U; CPU visionOS 25_6_0 like Mac OS X; GB)",
                  {"clientScreen": "WATCH", "platform": "MOBILE", "deviceMake": "Apple",
                   "deviceModel": "RealityDevice14,1", "osName": "visionOS", "osVersion": "25.6.0.23O471"},
                  sends_nonce=True)
IOS = Client("IOS", "21.02.3", "5", "com.google.ios.youtube/21.02.3 (iPhone16,2; U; CPU iOS 18_1_0 like Mac OS X)",
             {"deviceMake": "Apple", "deviceModel": "iPhone16,2", "osName": "iPhone", "osVersion": "18.1.0.22B83"})
# From a datacenter address YouTube answers about half of the /player calls with LOGIN_REQUIRED ("confirm you're
# not a bot") at random, and some URLs it hands out serve only the first ~1 MB (403 beyond: always so for IOS
# here, sometimes for visionOS). So several tries, each URL checked past its first megabyte before it is used.
ATTEMPTS = ((VISIONOS, False), (VISIONOS, True), (IOS, False), (VISIONOS, True), (VISIONOS, True), (IOS, True))
RETRY_PAUSE = 0.4


class RelayError(Exception):
    """`status` is what the client gets: 404 refused/unknown video, 502 upstream trouble, 503 busy."""

    def __init__(self, status: int, reason: str):
        super().__init__(reason)
        self.status, self.reason = status, reason


@dataclass
class Resolved:
    url: str
    length: int
    mime: str
    itag: int
    duration: float
    client: Client
    expires: float  # monotonic


def _nonce(n: int) -> str:
    alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"
    return "".join(secrets.choice(alphabet) for _ in range(n))


def pick_audio(root: dict) -> dict | None:
    """itag 140 (AAC in MP4), else another audio/mp4 format, with a plain URL; the original track of a dubbed
    video (marked default) before the dubs YouTube lists first. Never WebM/Opus."""
    sd = root.get("streamingData") or {}
    formats = [f for f in (sd.get("adaptiveFormats") or []) + (sd.get("formats") or [])
               if isinstance(f, dict) and f.get("url")]

    def preferred(matching: list[dict]) -> dict | None:
        for f in matching:
            if (f.get("audioTrack") or {}).get("audioIsDefault") is True:
                return f
        return matching[0] if matching else None

    return (preferred([f for f in formats if f.get("itag") == 140])
            or preferred([f for f in formats if str(f.get("mimeType", "")).startswith("audio/mp4")]))


def url_expiry(url: str) -> float | None:
    """The `expire` (unix time) googlevideo puts in its URLs."""
    v = parse_qs(urlparse(url).query).get("expire", [""])[0]
    return float(v) if v.isdigit() else None


def parse_range(header: str | None, length: int) -> tuple[int, int] | None | str:
    """`Range: bytes=a-b | a- | -n` -> (start, end inclusive); None for no/ignored header (whole file);
    "unsatisfiable" for a range past the end. Several ranges (multipart answers) and malformed headers are
    ignored, so the whole file is sent, as RFC 9110 allows."""
    if not header:
        return None
    unit, _, spec = header.strip().partition("=")
    if unit.strip().lower() != "bytes" or "," in spec:
        return None
    a, dash, b = spec.strip().partition("-")
    a, b = a.strip(), b.strip()
    if not dash or (a and not a.isdigit()) or (b and not b.isdigit()) or (not a and not b):
        return None
    if not a:  # suffix: the last n bytes
        n = int(b)
        if n == 0:
            return "unsatisfiable"
        return max(0, length - n), length - 1
    start = int(a)
    end = min(int(b), length - 1) if b else length - 1
    if start >= length:
        return "unsatisfiable"
    if end < start:
        return None
    return start, end


class Relay:
    """Resolution cache, the shared HTTP client and the cap on concurrent streams (one per process)."""

    def __init__(self, transport: httpx.AsyncBaseTransport | None = None, clock=time.monotonic,
                 wall=time.time, max_streams: int = MAX_STREAMS):
        self.transport, self.clock, self.wall, self.max_streams = transport, clock, wall, max_streams
        self.cache: dict[str, Resolved] = {}
        self.failures: dict[str, tuple[float, RelayError]] = {}
        self.active = 0
        self._visitor: tuple[str, float] | None = None
        self._client: httpx.AsyncClient | None = None
        self._loop = None
        self._inflight: dict[str, asyncio.Future] = {}

    # --- plumbing ------------------------------------------------------------------------------------
    def http(self) -> httpx.AsyncClient:
        loop = asyncio.get_running_loop()
        if self._client is None or self._loop is not loop:  # tests run each request on a new loop
            self._client = httpx.AsyncClient(
                transport=self.transport, follow_redirects=True,
                timeout=httpx.Timeout(20.0, connect=10.0),
                limits=httpx.Limits(max_connections=32, max_keepalive_connections=8))
            self._loop = loop
            self._inflight = {}
        return self._client

    async def aclose(self) -> None:
        if self._client is not None:
            try:
                await self._client.aclose()
            except RuntimeError:  # its loop is gone
                pass
            self._client = None

    def try_acquire(self) -> bool:
        if self.active >= self.max_streams:
            return False
        self.active += 1
        return True

    def release(self) -> None:
        self.active = max(0, self.active - 1)

    # --- resolution ----------------------------------------------------------------------------------
    async def visitor_data(self, fresh: bool = False) -> str:
        if not fresh and self._visitor and self.clock() - self._visitor[1] < VISITOR_TTL:
            return self._visitor[0]
        body = {"context": {"client": {"clientName": "WEB", "clientVersion": WEB_VERSION, "hl": "en", "gl": "US"}}}
        try:
            r = await self.http().post(VISITOR_URL, json=body, headers={"User-Agent": BROWSER_UA})
            token = (r.json().get("responseContext") or {}).get("visitorData") or ""
        except (httpx.HTTPError, ValueError, AttributeError):
            token = ""
        token = token.replace("%3D", "=").replace("%3d", "=")
        if token:
            self._visitor = (token, self.clock())
        return token or (self._visitor[0] if self._visitor else "")

    async def _player(self, video_id: str, client: Client, vd: str) -> dict:
        ctx = dict(client.fields, clientName=client.name, clientVersion=client.version, hl="en", gl="US",
                   utcOffsetMinutes=0, visitorData=vd)
        body = {"videoId": video_id, "context": {"client": ctx}, "contentCheckOk": True, "racyCheckOk": True}
        if client.sends_nonce:
            body.update(contentPlaybackNonce=_nonce(16), t=_nonce(12))
        r = await self.http().post(PLAYER_URL, content=json.dumps(body), headers={
            "Content-Type": "application/json", "User-Agent": client.user_agent, "X-Goog-Api-Format-Version": "2",
            "X-YouTube-Client-Name": client.id, "X-YouTube-Client-Version": client.version,
            "Origin": "https://www.youtube.com", "X-Goog-Visitor-Id": vd})
        if r.status_code != 200:
            raise RelayError(502, f"player HTTP {r.status_code}")
        try:
            return r.json()
        except ValueError:
            raise RelayError(502, "player: not JSON")

    async def _probe(self, url: str, client: Client, start: int, end: int) -> int | None:
        """The total length from a tiny ranged fetch, or None when it is refused."""
        try:
            r = await self.http().get(url, headers={"User-Agent": client.user_agent, "Range": f"bytes={start}-{end}",
                                                    "Accept-Encoding": "identity"})
        except httpx.HTTPError:
            return None
        total = r.headers.get("content-range", "").rpartition("/")[2]
        return int(total) if r.status_code == 206 and total.isdigit() else None

    async def _usable(self, url: str, client: Client, length: int) -> bool:
        """Whether the URL serves bytes past its first megabyte (the tail of the file)."""
        if length <= CHUNK:
            return True
        return await self._probe(url, client, length - 2, length - 1) == length

    async def _resolve_uncached(self, video_id: str) -> Resolved:
        last = RelayError(404, "no audio stream")
        refusal: RelayError | None = None  # a reason other than the bot check: the video's own answer
        for n, (client, fresh) in enumerate(ATTEMPTS):
            if n >= 2:
                await asyncio.sleep(RETRY_PAUSE)
            vd = await self.visitor_data(fresh=fresh)
            try:
                root = await self._player(video_id, client, vd)
            except httpx.HTTPError as e:
                last = RelayError(502, f"player {client.name}: {type(e).__name__}")
                continue
            except RelayError as e:
                last = e
                continue
            ps = root.get("playabilityStatus") or {}
            status = ps.get("status") or "OK"
            if status != "OK":
                # the bot check is about this server, not the video: not remembered as a refusal (502)
                last = RelayError(502 if status == "LOGIN_REQUIRED" else 404, str(ps.get("reason") or status)[:300])
                if status != "LOGIN_REQUIRED":
                    refusal = last
                log.info("relay player %s %s: %s", client.name, video_id, status)
                continue
            fmt = pick_audio(root)
            if fmt is None:
                last = RelayError(404, "no AAC audio stream")
                continue
            length = int(fmt["contentLength"]) if str(fmt.get("contentLength", "")).isdigit() else None
            if length is None:
                length = await self._probe(fmt["url"], client, 0, 0)
            if not length:
                last = RelayError(502, "audio length unknown")
                continue
            if length > MAX_LENGTH:
                raise RelayError(404, "too long to relay")
            if not await self._usable(fmt["url"], client, length):
                last = RelayError(502, f"{client.name} stream refused past the first megabyte")
                log.info("relay %s: %s URL serves only its start", video_id, client.name)
                continue
            details = root.get("videoDetails") or {}
            try:
                duration = float(details.get("lengthSeconds") or 0)
            except (TypeError, ValueError):
                duration = 0.0
            if not duration and str(fmt.get("approxDurationMs", "")).isdigit():
                duration = int(fmt["approxDurationMs"]) / 1000
            ttl = URL_TTL
            exp = url_expiry(fmt["url"])
            if exp is not None:
                ttl = min(ttl, exp - self.wall() - 600)
            log.info("relay resolved %s via %s itag %s", video_id, client.name, fmt.get("itag"))
            return Resolved(url=fmt["url"], length=length, mime=str(fmt.get("mimeType", "audio/mp4")).split(";")[0],
                            itag=int(fmt.get("itag") or 0), duration=duration, client=client,
                            expires=self.clock() + max(60.0, ttl))
        raise refusal or last

    async def resolve(self, video_id: str, refresh: bool = False) -> Resolved:
        """The cached resolution, else a new one (concurrent callers for one id share it). Raises RelayError."""
        if not VIDEO_ID.match(video_id):
            raise RelayError(404, "bad id")
        t = self.clock()
        self.http()  # binds the in-flight table to this loop
        if not refresh:
            hit = self.cache.get(video_id)
            if hit and hit.expires > t:
                return hit
            failed = self.failures.get(video_id)
            if failed and failed[0] > t:
                raise failed[1]
        fut = self._inflight.get(video_id)
        if fut is None:
            fut = asyncio.get_running_loop().create_future()
            self._inflight[video_id] = fut
            try:
                res = await self._resolve_uncached(video_id)
            except RelayError as e:
                if e.status == 404:
                    self.failures[video_id] = (self.clock() + FAIL_TTL, e)
                    self._trim(self.failures)
                fut.set_exception(e)
                fut.exception()  # retrieved: no "never retrieved" warning when nobody else waits
                raise
            except BaseException as e:
                fut.set_exception(RelayError(502, f"resolve: {type(e).__name__}"))
                fut.exception()
                raise
            finally:
                self._inflight.pop(video_id, None)
            self.cache[video_id] = res
            self.failures.pop(video_id, None)
            self._trim(self.cache)
            fut.set_result(res)
            return res
        return await asyncio.shield(fut)

    def _trim(self, table: dict) -> None:
        while len(table) > MAX_CACHE:
            table.pop(next(iter(table)))

    def cached(self, video_id: str) -> bool:
        """A resolution (or a remembered refusal) that answers without calling YouTube."""
        t = self.clock()
        hit, failed = self.cache.get(video_id), self.failures.get(video_id)
        return bool((hit and hit.expires > t) or (failed and failed[0] > t))

    def forget(self, video_id: str) -> None:
        self.cache.pop(video_id, None)

    # --- bytes ---------------------------------------------------------------------------------------
    async def open_chunk(self, res: Resolved, start: int, end: int) -> httpx.Response:
        """An open (streaming) upstream response for bytes start..end (inclusive, at most CHUNK)."""
        req = self.http().build_request("GET", res.url, headers={
            "User-Agent": res.client.user_agent, "Range": f"bytes={start}-{end}", "Accept-Encoding": "identity"})
        resp = await self.http().send(req, stream=True)
        if resp.status_code != 206:
            await resp.aclose()
            raise RelayError(502, f"upstream HTTP {resp.status_code}")
        return resp

    async def open_first(self, video_id: str, res: Resolved, start: int, end: int) -> tuple[Resolved, httpx.Response]:
        """The first piece, opened before the response headers go out: an expired or refused URL is resolved
        again once instead of answering 206 with no bytes."""
        stop = min(end, start + CHUNK - 1)
        try:
            return res, await self.open_chunk(res, start, stop)
        except (RelayError, httpx.HTTPError):
            self.forget(video_id)
            res = await self.resolve(video_id, refresh=True)
            return res, await self.open_chunk(res, start, stop)

    async def body(self, video_id: str, res: Resolved, first: httpx.Response, start: int, end: int,
                   on_done=None) -> AsyncIterator[bytes]:
        """Bytes start..end: the opened first piece, then CHUNK-sized ranged requests. A piece that fails is
        retried once with a fresh resolution; after that the response ends short (the client asks again)."""
        pos = start
        resp: httpx.Response | None = first
        retried = False
        try:
            while pos <= end:
                if resp is None:
                    stop = min(end, pos + CHUNK - 1)
                    try:
                        resp = await self.open_chunk(res, pos, stop)
                    except (RelayError, httpx.HTTPError):
                        if retried:
                            raise
                        retried = True
                        self.forget(video_id)
                        res = await self.resolve(video_id, refresh=True)
                        resp = await self.open_chunk(res, pos, stop)
                got = 0
                try:
                    async for data in resp.aiter_bytes():  # identity encoding: the bytes as sent
                        if pos + len(data) > end + 1:  # never more than was promised
                            data = data[:end + 1 - pos]
                        if data:
                            yield data
                            pos += len(data)
                            got += len(data)
                        if pos > end:
                            break
                finally:
                    await resp.aclose()
                    resp = None
                if got == 0:
                    raise RelayError(502, "upstream sent no bytes")
        except (RelayError, httpx.HTTPError) as e:
            log.warning("relay %s ended at %d of %d-%d: %s", video_id, pos, start, end, e)
        finally:
            if resp is not None:
                await resp.aclose()
            if on_done:
                on_done()
