"""HTTP side of the audio relay (relay.py): `/api/relay/check/<id>` and `/api/relay/audio/<id>`.

Only the app may use them: its key in `X-OTA-Key` or, for AVPlayer and the playback cache that fetch the audio
URL with no custom headers, `?k=`. Without a valid key the answer is the same 404 as an unknown path, and wrong
keys count against the per-network credential limiter of the downloads (access.py).
"""
from __future__ import annotations

from typing import Callable

import httpx

from fastapi import FastAPI, HTTPException, Request
from fastapi.responses import JSONResponse, Response
from starlette.responses import StreamingResponse

from . import access, auth
from .relay import VIDEO_ID, Relay, RelayError, parse_range

KEY_HEADER = "x-ota-key"
# Requests per network per hour. AVPlayer reads a song in several ranged requests (and the playback cache in
# 4 MB ones), so this allows a few hundred relayed songs an hour; new videos resolved (YouTube calls made by
# this server) are limited much harder, so the relay can't be used to make this address look like a bot.
REQUESTS_PER_HOUR = 1500
RESOLVES_PER_HOUR = 60
KEY_REQUESTS_PER_HOUR = 20000  # all clients together (there is one app key)


class _Relayed(StreamingResponse):
    """A streaming response that always runs `cleanup` (closing the upstream piece, freeing the stream slot),
    also when the client goes away before or while the body is sent."""

    def __init__(self, *args, cleanup: Callable, **kwargs):
        super().__init__(*args, **kwargs)
        self._cleanup = cleanup

    async def __call__(self, scope, receive, send):
        try:
            await super().__call__(scope, receive, send)
        finally:
            await self._cleanup()


def install(app: FastAPI, relay: Relay, *, app_key: str, rate_key: Callable[[Request], str],
            credential_limiter: auth.RateLimiter) -> None:
    per_ip = auth.RateLimiter(REQUESTS_PER_HOUR, 3600)
    resolves = auth.RateLimiter(RESOLVES_PER_HOUR, 3600)
    per_key = auth.RateLimiter(KEY_REQUESTS_PER_HOUR, 3600)

    def authorize(request: Request, video_id: str) -> None:
        given = request.headers.get(KEY_HEADER, "").strip() or request.query_params.get("k", "")
        if not given:
            raise HTTPException(404)
        bucket = "credential:" + rate_key(request)
        if credential_limiter.blocked(bucket):
            raise HTTPException(429)
        if not access.same(given, app_key):
            credential_limiter.hit(bucket)
            raise HTTPException(404)
        if not VIDEO_ID.match(video_id):
            raise HTTPException(404)
        net = "relay:" + rate_key(request)
        if per_ip.blocked(net) or per_key.blocked("key"):
            raise HTTPException(429, headers={"Retry-After": "60"})
        per_ip.hit(net)
        per_key.hit("key")

    async def resolve(request: Request, video_id: str):
        if not relay.cached(video_id):
            net = "resolve:" + rate_key(request)
            if resolves.blocked(net):
                raise HTTPException(429, headers={"Retry-After": "300"})
            resolves.hit(net)
        return await relay.resolve(video_id)

    @app.get("/api/relay/check/{video_id}")
    async def relay_check(request: Request, video_id: str):
        """Whether this server can play the video's audio: {ok, reason, duration, length}."""
        authorize(request, video_id)
        try:
            res = await resolve(request, video_id)
        except RelayError as e:
            return JSONResponse({"ok": False, "reason": e.reason}, headers={"Cache-Control": "no-store"})
        return JSONResponse({"ok": True, "reason": None, "duration": res.duration, "length": res.length,
                             "mime": "audio/mp4"}, headers={"Cache-Control": "no-store"})

    @app.api_route("/api/relay/audio/{video_id}", methods=["GET", "HEAD"])
    async def relay_audio(request: Request, video_id: str):
        authorize(request, video_id)
        try:
            res = await resolve(request, video_id)
        except RelayError as e:
            raise HTTPException(e.status)
        rng = parse_range(request.headers.get("range"), res.length)
        base = {"Accept-Ranges": "bytes", "Cache-Control": "no-store"}
        if rng == "unsatisfiable":
            return Response(status_code=416, headers={**base, "Content-Range": f"bytes */{res.length}"})
        start, end = rng or (0, res.length - 1)
        status = 206 if rng else 200
        headers = {**base, "Content-Length": str(end - start + 1)}
        if rng:
            headers["Content-Range"] = f"bytes {start}-{end}/{res.length}"
        if request.method == "HEAD":
            return Response(status_code=status, headers=headers, media_type="audio/mp4")
        if not relay.try_acquire():
            raise HTTPException(503, headers={"Retry-After": "5"})
        released = False

        def release():
            nonlocal released
            if not released:
                released = True
                relay.release()

        try:
            res, first = await relay.open_first(video_id, res, start, end)
        except BaseException as e:  # the slot comes back whatever failed (a cancelled request too)
            release()
            if isinstance(e, RelayError):
                raise HTTPException(e.status)
            if isinstance(e, httpx.HTTPError):
                raise HTTPException(502)
            raise

        async def cleanup():
            await first.aclose()
            release()

        return _Relayed(relay.body(video_id, res, first, start, end, on_done=release), status_code=status,
                        headers=headers, media_type="audio/mp4", cleanup=cleanup)
