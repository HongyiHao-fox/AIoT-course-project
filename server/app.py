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

# 复用 voice_recognized/ 里的地点搜索、路线规划和语音识别代码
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
# 行程编号的前缀：服务器每次启动不同，App 不会把重启前后的两个行程当成同一个
BOOT_ID = secrets.token_hex(2)
# 设置了这个环境变量后，ESP32 每次请求都要带 X-Device-Token 头
TOKEN_ENV = "NAV_DEVICE_TOKEN"


class Location(BaseModel):
    lat: float
    # ESP32 用 "lng" 或 "lon" 都可以
    lng: float = Field(validation_alias=AliasChoices("lng", "lon"))
    # GPS 精度（米），可以不给
    acc: float | None = None


class DestinationText(BaseModel):
    text: str = Field(min_length=1)


class CloudState:
    """云端保存的状态：最新 GPS、当前目的地和路线（只支持一台设备）。"""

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
        # ESP32 是否已经收到当前目的地的 dest 消息（目的地要等有 GPS 才能搜索）
        self.dest_announced = False
        # 当前行程的编号；每设置一个目的地换一个
        self.trip = None
        self.trip_count = 0
        # 到达以后这个行程就结束了：之后的 GPS 只回这条消息，不再请求 Google
        self.arrived_message = None

    def _placeholder(self, status):
        """还没有目的地或 GPS 时返回的 JSON，字段和 Navigator.update() 的结果一样。"""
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
        """设置新目的地；如果已经有 GPS，马上算路线。"""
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
        """保存上传的 GPS（accuracy 是精度，米）；有目的地时返回路线。"""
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
        """用户结束导航，返回结束的行程编号。"""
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
        """音频 -> 文字。第一次调用时才加载 faster-whisper。"""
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
    """调用会请求 Google 的函数，把错误变成 HTTP 错误码。"""
    try:
        return func(*args)
    except ValueError as exc:
        raise HTTPException(status_code=400, detail=str(exc)) from None
    except requests.RequestException as exc:
        print(f"[cloud] Google API 请求失败：{exc}")
        raise HTTPException(status_code=502, detail=f"Google API request failed: {exc}") from None


def create_app(state, token=None):
    app = FastAPI(title="导航云端", description="ESP32 上传 GPS，返回步行路线")

    # 所有错误都返回 {"status": "error", "error": "..."}，ESP32 只需要看 status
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
        """ESP32 上传 GPS，返回路线 JSON。"""
        try:
            origin = parse_latlng(loc.lat, loc.lng)
        except ValueError as exc:
            raise HTTPException(status_code=400, detail=str(exc)) from None
        return call_google(state.update_location, origin, loc.acc)

    @app.post("/api/destination", dependencies=auth)
    def set_destination(body: DestinationText):
        """用文字设置目的地，例如 {"text": "Take me to Butler Library"}。"""
        return call_google(
            state.set_destination, {"text": body.text, "source": "text_input"}
        )

    async def recognize_body(request):
        """读取请求体里的音频并识别，返回 (asr, timing)。"""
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
        """用录音设置目的地：请求体直接放音频文件（wav / m4a / mp3 …）。"""
        asr, timing = await recognize_body(request)
        return await run_in_threadpool(call_google, state.set_destination, asr, timing)

    @app.get("/api/route", dependencies=auth)
    def latest_route():
        """返回最近一次的结果，不会请求 Google。"""
        return state.latest()

    # ---------- iPhone 转发 ESP32 的消息（协议见 docs/ble_protocol.md） ----------

    def destination_reply(asr, timing=None):
        """设置目的地，返回要发给 ESP32 的消息：听到什么、目的地、导航指令。"""
        try:
            result = call_google(state.set_destination, asr, timing)
        except HTTPException as exc:
            if exc.status_code != 400:
                raise
            # 没听出目的地（例如录音里没有说话），让 ESP32 提示用户再说一次
            return {"to_device": [heard_message(asr), {"t": "dest", "status": "not_understood"}]}
        state.dest_announced = result["status"] != "waiting_for_gps"
        nav = nav_message(result, state.trip)
        if nav["status"] == "arrived":
            state.arrived_message = nav
        return {"to_device": [heard_message(asr), dest_message(result, state.trip), nav]}

    @app.post("/api/device/message", dependencies=auth)
    def device_message(msg: dict[str, Any] = Body(...)):
        """iPhone 转发 ESP32 的一条 JSON 消息，返回要发回 ESP32 的消息列表。"""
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
            # 目的地是在没有 GPS 时设置的：第一次有结果时告诉 ESP32 找到的地点
            if state.navigator is not None and not state.dest_announced:
                to_device.append(dest_message(result, state.trip))
                state.dest_announced = True
            nav = nav_message(result, state.trip)
            if nav["status"] == "arrived":
                state.arrived_message = nav
            to_device.append(nav)
            return {"to_device": to_device}
        if kind == "nav_end":
            # App 上点了「结束导航」
            return {"to_device": [with_trip({"t": "nav", "status": "ended"}, state.end())]}
        if kind == "dest_text":
            # iPhone 上手动输入目的地（没有 ESP32 录音时测试用）
            return destination_reply({"text": str(msg.get("text", "")), "source": "text_input"})
        # 其他类型（例如 lidar）先收下不处理，以后在这里加
        return {"to_device": [], "ignored": kind}

    @app.post("/api/device/audio", dependencies=auth)
    async def device_audio(request: Request):
        """iPhone 转发 ESP32 麦克风录的目的地（WAV），返回要发回 ESP32 的消息列表。"""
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
