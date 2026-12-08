import argparse
import io
import os
import secrets
import sys
import threading
import time
from pathlib import Path
from typing import Any

import requests
import uvicorn
from fastapi import Body, Depends, FastAPI, Header, HTTPException, Request
from fastapi.concurrency import run_in_threadpool
from fastapi.encoders import jsonable_encoder
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse, RedirectResponse
from pydantic import AliasChoices, BaseModel, Field
from starlette.exceptions import HTTPException as StarletteHTTPException

# Reuse place search, route planning, and speech recognition from voice_recognized/.
VOICE_DIR = Path(__file__).resolve().parents[1] / "voice_recognized"
sys.path.insert(0, str(VOICE_DIR))

from nav_server import (  # noqa: E402
    DEFAULT_LANGUAGE,
    DEFAULT_OFF_ROUTE_M,
    Navigator,
    extract_destination,
    get_api_key,
    parse_latlng,
)

from device import dest_message, heard_message, nav_message, with_trip  # noqa: E402

MAX_AUDIO_BYTES = 10 * 1024 * 1024
# Each server launch uses a distinct trip ID prefix so the app does not confuse trips across restarts.
BOOT_ID = secrets.token_hex(2)
# When this environment variable is set, every ESP32 request must include the X-Device-Token header.
TOKEN_ENV = "NAV_DEVICE_TOKEN"


class Location(BaseModel):
    lat: float
    # Accept either "lng" or "lon" from the ESP32.
    lng: float = Field(validation_alias=AliasChoices("lng", "lon"))
    # GPS accuracy in meters; optional.
    acc: float | None = None


class DestinationText(BaseModel):
    text: str = Field(min_length=1)


class CloudState:
    """Cloud state containing the latest GPS fix, current destination, and route (one device only)."""

    def __init__(
        self,
        api_key,
        off_route_m=DEFAULT_OFF_ROUTE_M,
        language=DEFAULT_LANGUAGE,
        asr_device="auto",
    ):
        self.api_key = api_key
        self.off_route_m = off_route_m
        self.language = language
        self.asr_device = asr_device
        self.accuracy = None
        self._lock = threading.Lock()
        self._asr_lock = threading.Lock()
        self._asr_model = None
        self._asr_used_device = None
        self.navigator = None
        self.location = None
        self.location_time = None
        self.last_result = None
        # Whether the ESP32 has received the current dest message; place search waits for a GPS fix.
        self.dest_announced = False
        # Current trip ID; changes each time a destination is set.
        self.trip = None
        self.trip_count = 0
        # After arrival, return this message for later GPS updates without requesting Google again.
        self.arrived_message = None

    def _placeholder(self, status):
        """Return the same JSON shape as Navigator.update() when destination or GPS is unavailable."""
        nav = self.navigator
        return {
            "status": status,
            "asr": nav.asr if nav else None,
            "query": nav.query if nav else None,
            "origin": (
                {"lat": self.location[0], "lng": self.location[1]}
                if self.location
                else None
            ),
            "destination": None,
            "route": None,
            "route_cached": False,
            "timing": dict(nav.timing) if nav else {},
        }

    def set_destination(self, asr, timing=None):
        """Set a new destination and calculate a route immediately if GPS is available."""
        query = extract_destination(asr.get("text", ""))
        if not query:
            raise ValueError("Couldn't recognize a destination. Please say it again")
        with self._lock:
            self.navigator = Navigator(
                asr,
                query,
                self.api_key,
                off_route_m=self.off_route_m,
                language=self.language,
                timing=timing,
            )
            self.trip_count += 1
            self.trip = f"{BOOT_ID}-{self.trip_count}"
            self.arrived_message = None
            print(f"[cloud] 新目的地：{query}（行程 {self.trip}）")
            self.dest_announced = False
            self.last_result = self._placeholder("waiting_for_gps")
            if self.location is not None:
                self.last_result = self.navigator.update(self.location, self.accuracy)
            return self.last_result

    def update_location(self, origin, accuracy=None):
        """Store an uploaded GPS fix; accuracy is optional and measured in meters. Return a route if a destination exists."""
        with self._lock:
            self.location = origin
            self.accuracy = accuracy
            self.location_time = time.time()
            if self.navigator is None:
                self.last_result = self._placeholder("no_destination")
            elif self.arrived_message is None:
                self.last_result = self.navigator.update(origin, accuracy)
            return self.last_result

    def end(self):
        """End navigation and return the ended trip ID."""
        with self._lock:
            trip = self.trip
            self.navigator = None
            self.trip = None
            self.arrived_message = None
            self.dest_announced = False
            self.last_result = None
            return trip

    def latest(self):
        return self.last_result or self._placeholder("no_destination")

    def recognize(self, audio_bytes):
        """Transcribe audio; load faster-whisper only on the first call."""
        from asr import load_model, transcribe

        timing = {}
        with self._asr_lock:
            if self._asr_model is None:
                start_time = time.time()
                self._asr_model, self._asr_used_device = load_model(self.asr_device)
                timing["model_load_s"] = round(time.time() - start_time, 2)
            asr = transcribe(self._asr_model, io.BytesIO(audio_bytes))
        asr.update({"source": "audio", "device": self._asr_used_device})
        timing["asr_s"] = asr.pop("asr_time_s", None)
        return asr, timing


def call_google(func, *args):
    """Call a function that requests Google and convert errors to HTTP status codes."""
    try:
        return func(*args)
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from None
    except requests.RequestException as exc:
        print(f"[cloud] Google API 请求失败：{exc}")
        raise HTTPException(status_code=502, detail=f"Google API request failed: {exc}") from None


def create_app(state, token=None):
    app = FastAPI(title="导航云端", description="ESP32 上传 GPS，返回步行路线")

    # All errors return {"status": "error", "error": "..."}; the ESP32 only needs to check status.
    @app.exception_handler(StarletteHTTPException)
    async def http_error(request, exc):
        return JSONResponse(
            status_code=exc.status_code,
            content={"status": "error", "error": exc.detail},
        )

    @app.exception_handler(RequestValidationError)
    async def validation_error(request, exc):
        return JSONResponse(
            status_code=422,
            content={
                "status": "error",
                "error": "Invalid request format",
                "detail": jsonable_encoder(exc.errors()),
            },
        )

    def check_token(x_device_token: str | None = Header(default=None)):
        if token and not secrets.compare_digest(x_device_token or "", token):
            raise HTTPException(status_code=401, detail="Invalid device token")

    auth = [Depends(check_token)]

    @app.get("/", include_in_schema=False)
    def index():
        return RedirectResponse("/docs")

    @app.get("/api/health")
    def health():
        return {
            "status": "ok",
            "destination_set": state.navigator is not None,
            "has_gps": state.location is not None,
            "token_required": bool(token),
        }

    @app.post("/api/location", dependencies=auth)
    def upload_location(loc: Location):
        """Accept an ESP32 GPS upload and return route JSON."""
        try:
            origin = parse_latlng(loc.lat, loc.lng)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from None
        return call_google(state.update_location, origin, loc.acc)

    @app.post("/api/destination", dependencies=auth)
    def set_destination(body: DestinationText):
        """Set a destination from text, for example {"text": "Take me to Butler Library"}."""
        return call_google(
            state.set_destination, {"text": body.text, "source": "text_input"}
        )

    async def recognize_body(request):
        """Read and transcribe audio from the request body; return (asr, timing)."""
        data = await request.body()
        if not data:
            raise HTTPException(status_code=400, detail="The request body contains no audio")
        if len(data) > MAX_AUDIO_BYTES:
            raise HTTPException(status_code=413, detail="Audio too large (10 MB max)")
        try:
            return await run_in_threadpool(state.recognize, data)
        except ImportError:
            raise HTTPException(
                status_code=503, detail="faster-whisper is not installed on the server"
            ) from None
        except Exception as exc:
            raise HTTPException(
                status_code=400, detail=f"Speech recognition failed (wrong audio format?): {exc}"
            ) from None

    @app.post("/api/destination/audio", dependencies=auth)
    async def set_destination_audio(request: Request):
        """Set a destination from a recording; the request body contains a WAV, M4A, MP3, or other audio file."""
        asr, timing = await recognize_body(request)
        return await run_in_threadpool(call_google, state.set_destination, asr, timing)

    @app.get("/api/route", dependencies=auth)
    def latest_route():
        """Return the latest result without requesting Google."""
        return state.latest()

    # ---------- Messages relayed from iPhone to ESP32 (see docs/ble_protocol.md) ----------

    def destination_reply(asr, timing=None):
        """Set a destination and return messages for the ESP32: recognized speech, destination, and navigation instructions."""
        try:
            result = call_google(state.set_destination, asr, timing)
        except HTTPException as exc:
            if exc.status_code != 400:
                raise
            # If no destination was recognized (for example, silence), ask the ESP32 to prompt the user again.
            return {"to_device": [heard_message(asr), {"t": "dest", "status": "not_understood"}]}
        state.dest_announced = result["status"] != "waiting_for_gps"
        nav = nav_message(result, state.trip)
        if nav["status"] == "arrived":
            state.arrived_message = nav
        return {"to_device": [heard_message(asr), dest_message(result, state.trip), nav]}

    @app.post("/api/device/message", dependencies=auth)
    def device_message(msg: dict[str, Any] = Body(...)):
        """Relay one ESP32 JSON message from the iPhone and return messages to send back to the ESP32."""
        kind = msg.get("t")
        if kind == "gps":
            try:
                origin = parse_latlng(msg.get("lat"), msg.get("lng", msg.get("lon")))
            except ValueError as exc:
                raise HTTPException(status_code=400, detail=str(exc)) from None
            accuracy = msg.get("acc")
            if not isinstance(accuracy, (int, float)) or accuracy <= 0:
                accuracy = None
            result = call_google(state.update_location, origin, accuracy)
            if state.arrived_message is not None:
                return {"to_device": [state.arrived_message]}
            to_device = []
            # If the destination was set before GPS was available, report the found place with the first result.
            if state.navigator is not None and not state.dest_announced:
                to_device.append(dest_message(result, state.trip))
                state.dest_announced = True
            nav = nav_message(result, state.trip)
            if nav["status"] == "arrived":
                state.arrived_message = nav
            to_device.append(nav)
            return {"to_device": to_device}
        if kind == "nav_end":
            # The user ended navigation in the app.
            return {"to_device": [with_trip({"t": "nav", "status": "ended"}, state.end())]}
        if kind == "dest_text":
            # Destination entered manually on iPhone (for testing without an ESP32 recording).
            return destination_reply({"text": str(msg.get("text", "")), "source": "text_input"})
        # Accept other message types (such as lidar) without processing; add handling here if needed.
        return {"to_device": [], "ignored": kind}

    @app.post("/api/device/audio", dependencies=auth)
    async def device_audio(request: Request):
        """Relay an ESP32 microphone WAV recording from the iPhone and return messages to send back to the ESP32."""
        asr, timing = await recognize_body(request)
        return await run_in_threadpool(destination_reply, asr, timing)

    return app


def main():
    parser = argparse.ArgumentParser(description="导航云端：ESP32 上传 GPS，返回步行路线")
    parser.add_argument("--text", help="启动时就设置目的地（文字）")
    parser.add_argument("--audio", help="启动时就设置目的地（音频文件）")
    parser.add_argument(
        "--device",
        default="auto",
        choices=["auto", "mps", "cpu", "cuda"],
        help="语音识别使用的设备",
    )
    parser.add_argument("--host", default="0.0.0.0")
    parser.add_argument("--port", type=int, default=8000, help="端口，默认 8000（AutoDL 用 6006）")
    parser.add_argument(
        "--off-route-m",
        type=float,
        default=DEFAULT_OFF_ROUTE_M,
        help=f"离路线超过多少米算偏离并重新规划，默认 {DEFAULT_OFF_ROUTE_M:g}",
    )
    parser.add_argument(
        "--language",
        default=DEFAULT_LANGUAGE,
        help=f"导航文字的语言，默认 {DEFAULT_LANGUAGE}（英文用 en-US）",
    )
    args = parser.parse_args()
    if args.text and args.audio:
        parser.error("--text 和 --audio 只能选一个")

    state = CloudState(
        get_api_key(),
        off_route_m=args.off_route_m,
        language=args.language,
        asr_device=args.device,
    )
    try:
        if args.text:
            state.set_destination({"text": args.text, "source": "text_input"})
        elif args.audio:
            asr, timing = state.recognize(Path(args.audio).read_bytes())
            asr["audio_file"] = args.audio
            print("识别结果:", asr["text"])
            state.set_destination(asr, timing)
    except ValueError as exc:
        sys.exit(str(exc))

    token = os.environ.get(TOKEN_ENV, "").strip() or None
    if not token:
        print(f"[cloud] 注意：没有设置 {TOKEN_ENV}，任何人都能调用这个服务，并消耗你的 Google API 额度")

    print(f"ESP32 上传 GPS：POST http://<服务器地址>:{args.port}/api/location")
    print('             JSON：{"lat": 40.8075, "lng": -73.9626}')
    print(f"浏览器打开 http://127.0.0.1:{args.port}/docs 可以直接测试每个接口")
    uvicorn.run(create_app(state, token), host=args.host, port=args.port, access_log=False)


if __name__ == "__main__":
    main()
