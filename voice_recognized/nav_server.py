import argparse
import json
import math
import os
import re
import sys
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

import requests


SRC_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SRC_DIR))

from route_progress import RouteTracker, decode_polyline  # noqa: E402

DEFAULT_AUDIO = SRC_DIR / "test.m4a"

SEARCH_RADIUS_M = 2000.0
# 离路线超过这个距离（米）算偏离；GPS 精度差时会自动放宽（精度的 1.5 倍）
DEFAULT_OFF_ROUTE_M = 25.0
# 连续几次偏离才重新规划路线，避免 GPS 跳一下就花钱请求 Google
OFF_ROUTE_READINGS = 2
# 导航文字、地点名称的语言：zh-CN 中文，en-US 英文
DEFAULT_LANGUAGE = "zh-CN"

PLACES_URL = "https://places.googleapis.com/v1/places:searchText"
ROUTES_URL = "https://routes.googleapis.com/directions/v2:computeRoutes"


def get_api_key():
    key = os.environ.get("GOOGLE_MAPS_API_KEY", "").strip()
    if not key:
        sys.exit(
            "缺少 GOOGLE_MAPS_API_KEY 环境变量。"
            "请先设置你的 Google Maps API Key。"
        )
    return key


def parse_latlng(lat, lng):
    """检查 GPS 坐标，返回 (lat, lng)；不合法时抛出 ValueError。"""
    if lat is None or lng is None:
        raise ValueError("缺少 GPS 坐标，请使用 /json?lat=纬度&lng=经度")
    try:
        lat, lng = float(lat), float(lng)
    except ValueError:
        raise ValueError("lat 和 lng 必须是数字") from None
    if not (-90 <= lat <= 90 and -180 <= lng <= 180):
        raise ValueError("GPS 坐标超出范围")
    if lat == 0 and lng == 0:
        # 很多 GPS 库在还没有定位时返回 0,0
        raise ValueError("GPS 还没有定位（收到 0,0）")
    return lat, lng


def origin_arg(text):
    """解析命令行的 --origin 纬度,经度"""
    try:
        parts = text.split(",")
        if len(parts) != 2:
            raise ValueError("需要用逗号分开的两个数字")
        return parse_latlng(*parts)
    except ValueError as exc:
        raise argparse.ArgumentTypeError(
            f"格式应为 纬度,经度，例如 40.8075,-73.9626（{exc}）"
        ) from None


def haversine_m(a, b):
    """两个 (lat, lng) 之间的距离，单位米"""
    lat1, lng1 = map(math.radians, a)
    lat2, lng2 = map(math.radians, b)
    h = (
        math.sin((lat2 - lat1) / 2) ** 2
        + math.cos(lat1) * math.cos(lat2) * math.sin((lng2 - lng1) / 2) ** 2
    )
    return 2 * 6371000.0 * math.asin(math.sqrt(h))


def extract_destination(text):
    """从用户说的话中去掉常见的导航前缀。"""
    original_text = text.strip()
    destination = original_text.rstrip("。？！？，,.!? ")

    chinese_prefix = (
        r"^(?:请问|请)?"
        r"(?:带我去|带我到|导航到|导航去|我要去|我想去|去)\s*"
    )
    english_prefix = (
        r"^(?:please\s+)?"
        r"(?:(?:can you)\s+)?"
        r"(?:take me to|navigate to|go to|guide me to|"
        r"how do i get to|i want to go to)\s*"
        r"(?:the\s+)?"
    )

    destination = re.sub(chinese_prefix, "", destination).strip()
    destination = re.sub(
        english_prefix,
        "",
        destination,
        flags=re.IGNORECASE
    ).strip()

    return destination or original_text


def search_place(query, origin, api_key, language=DEFAULT_LANGUAGE):
    """在 origin 附近搜索地点，返回第一个有坐标的结果。"""
    response = requests.post(
        PLACES_URL,
        headers={
            "Content-Type": "application/json",
            "X-Goog-Api-Key": api_key,
            "X-Goog-FieldMask": (
                "places.id,"
                "places.displayName,"
                "places.formattedAddress,"
                "places.location"
            ),
        },
        json={
            "textQuery": query,
            "languageCode": language,
            "locationBias": {
                "circle": {
                    "center": {
                        "latitude": origin[0],
                        "longitude": origin[1],
                    },
                    "radius": SEARCH_RADIUS_M,
                }
            },
        },
        timeout=10,
    )
    response.raise_for_status()

    for place in response.json().get("places", []):
        location = place.get("location", {})
        # 没有坐标的地点无法规划路线，跳过
        if location.get("latitude") is None or location.get("longitude") is None:
            continue
        return {
            "name": place.get("displayName", {}).get("text", ""),
            "address": place.get("formattedAddress", ""),
            "place_id": place.get("id", ""),
            "lat": location["latitude"],
            "lng": location["longitude"],
        }
    return None


def walk_route(origin, destination, api_key, language=DEFAULT_LANGUAGE):
    response = requests.post(
        ROUTES_URL,
        headers={
            "Content-Type": "application/json",
            "X-Goog-Api-Key": api_key,
            "X-Goog-FieldMask": ",".join(
                [
                    "routes.distanceMeters",
                    "routes.duration",
                    "routes.legs.steps.distanceMeters",
                    "routes.legs.steps.staticDuration",
                    "routes.legs.steps.navigationInstruction",
                    "routes.legs.steps.startLocation",
                    "routes.legs.steps.endLocation",
                    # 每一步的详细形状，用来判断走到了哪一步、有没有偏离路线
                    "routes.legs.steps.polyline.encodedPolyline",
                ]
            ),
        },
        json={
            "origin": {
                "location": {
                    "latLng": {
                        "latitude": origin[0],
                        "longitude": origin[1],
                    }
                }
            },
            "destination": {
                "location": {
                    "latLng": {
                        "latitude": destination["lat"],
                        "longitude": destination["lng"],
                    }
                }
            },
            "travelMode": "WALK",
            "languageCode": language,
        },
        timeout=10,
    )
    response.raise_for_status()

    routes = response.json().get("routes", [])
    if not routes:
        return None

    route = routes[0]
    legs = route.get("legs", [])
    if not legs:
        return None

    steps = []

    for index, step in enumerate(legs[0].get("steps", []), 1):
        navigation = step.get("navigationInstruction", {})
        instruction_lines = [
            line
            for line in navigation.get("instructions", "").split("\n")
            if line
        ]

        steps.append(
            {
                "step": index,
                "maneuver": navigation.get("maneuver", ""),
                "instruction": (
                    instruction_lines[0] if instruction_lines else ""
                ),
                "notes": instruction_lines[1:],
                "distance_m": step.get("distanceMeters", 0),
                "duration": step.get("staticDuration", ""),
                "start": step.get("startLocation", {}).get("latLng", {}),
                "end": step.get("endLocation", {}).get("latLng", {}),
                "polyline": [
                    [round(lat, 6), round(lng, 6)]
                    for lat, lng in decode_polyline(
                        step.get("polyline", {}).get("encodedPolyline", "")
                    )
                ],
            }
        )

    return {
        "distance_m": route.get("distanceMeters", 0),
        "duration": route.get("duration", ""),
        "steps": steps,
    }


class Navigator:
    """保存目的地；根据 GPS 跟踪走到了路线的哪一步，只有偏离路线时才重新请求 Google。"""

    def __init__(
        self,
        asr,
        query,
        api_key,
        off_route_m=DEFAULT_OFF_ROUTE_M,
        language=DEFAULT_LANGUAGE,
        timing=None,
    ):
        self.asr = asr
        self.query = query
        self.api_key = api_key
        self.off_route_m = off_route_m
        self.language = language
        self.timing = dict(timing or {})
        self._lock = threading.Lock()  # 同时来多个请求时，只调用一次 Google
        self._searched = False
        self._destination = None
        self._route = None
        self._route_origin = None
        self._tracker = None
        self._off_route_count = 0

    def update(self, origin, accuracy_m=None):
        """用当前 GPS 位置返回结果 JSON（dict）。accuracy_m 是 GPS 精度（米），可以不给。"""
        with self._lock:
            # 第一次收到 GPS 时才搜索地点，用 GPS 位置做搜索范围；之后不再重复搜索
            if not self._searched:
                start_time = time.time()
                self._destination = search_place(
                    self.query, origin, self.api_key, language=self.language
                )
                self.timing["places_s"] = round(time.time() - start_time, 2)
                self._searched = True

            route_cached = True
            progress = None
            if self._destination:
                # GPS 精度差时放宽偏离判断，避免信号漂移就重新规划
                threshold = self.off_route_m
                if accuracy_m:
                    threshold = max(threshold, 1.5 * float(accuracy_m))
                if self._tracker is not None:
                    progress = self._tracker.locate(origin, threshold)
                    if progress["off_route_m"] > threshold:
                        self._off_route_count += 1
                    else:
                        self._off_route_count = 0

                if self._needs_route(origin):
                    reason = "偏离路线，重新规划" if self._route else "规划路线"
                    start_time = time.time()
                    self._route = walk_route(
                        origin, self._destination, self.api_key, language=self.language
                    )
                    self.timing["routes_s"] = round(time.time() - start_time, 2)
                    self._route_origin = origin
                    self._off_route_count = 0
                    steps = (self._route or {}).get("steps")
                    self._tracker = RouteTracker(steps, origin) if steps else None
                    progress = self._tracker.locate(origin, threshold) if self._tracker else None
                    route_cached = False
                    print(f"[nav] {reason}，起点 {origin[0]:.6f},{origin[1]:.6f}")

            if not self._destination:
                status = "place_not_found"
            elif not self._route:
                status = "route_not_found"
            else:
                status = "ok"

            return {
                "status": status,
                "asr": self.asr,
                "query": self.query,
                "origin": {
                    "lat": origin[0],
                    "lng": origin[1],
                },
                "destination": self._destination,
                "route": self._route,
                # True 表示这次没有请求 Google 路线（沿用已有路线）
                "route_cached": route_cached,
                # 走到了第几步、离下一个转弯多远、离路线多远（见 route_progress.py）
                "progress": progress,
                "timing": dict(self.timing),
            }

    def _needs_route(self, origin):
        if self._route is not None:
            return self._off_route_count >= OFF_ROUTE_READINGS
        # 还没有路线（或上次没找到）：离上次尝试的地方足够远才再试，避免每次 GPS 都请求
        return (
            self._route_origin is None
            or haversine_m(origin, self._route_origin) >= self.off_route_m
        )


class JsonHandler(BaseHTTPRequestHandler):
    navigator = None  # 在 main() 里设置
    output_path = None

    def do_GET(self):
        url = urlsplit(self.path)
        if url.path != "/json":
            self.send_json(404, {"status": "error", "error": "请使用 GET /json?lat=纬度&lng=经度"})
            return

        params = parse_qs(url.query)
        try:
            origin = parse_latlng(
                params.get("lat", [None])[0],
                params.get("lng", [None])[0],
            )
        except ValueError as exc:
            self.send_json(400, {"status": "error", "error": str(exc)})
            return

        # 可选：GPS 精度（米），例如 /json?lat=..&lng=..&acc=8
        try:
            accuracy = float(params["acc"][0]) if "acc" in params else None
        except ValueError:
            accuracy = None

        try:
            result = self.navigator.update(origin, accuracy)
        except requests.RequestException as exc:
            print(f"[nav] Google API 请求失败：{exc}")
            self.send_json(502, {"status": "error", "error": f"Google API 请求失败：{exc}"})
            return

        if self.output_path:
            save_json(result, self.output_path)
        self.send_json(200, result)

    def send_json(self, code, data):
        body = json.dumps(data, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Connection", "close")
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, format_string, *args):
        # 减少每次 ESP32 轮询时打印的访问日志
        pass


def save_json(data, path):
    Path(path).write_text(
        json.dumps(data, ensure_ascii=False, indent=2),
        encoding="utf-8",
    )


def main():
    parser = argparse.ArgumentParser(
        description="语音目的地识别、步行路线查询，并通过 HTTP 提供 JSON（起点来自 ESP32 的 GPS）"
    )
    parser.add_argument(
        "audio",
        nargs="?",
        default=str(DEFAULT_AUDIO),
        help="音频文件路径",
    )
    parser.add_argument(
        "--text",
        help="直接输入目的地文字，跳过语音识别",
    )
    parser.add_argument(
        "--device",
        default="auto",
        choices=["auto", "mps", "cpu", "cuda"],
        help="语音识别使用的设备",
    )
    parser.add_argument(
        "-o",
        "--output",
        help="将结果另外保存为 JSON 文件（--serve 时每次请求都会更新）",
    )
    parser.add_argument(
        "--serve",
        action="store_true",
        help="启动 HTTP 服务，ESP32 用 GET /json?lat=&lng= 发送 GPS 并获取 JSON",
    )
    parser.add_argument(
        "--port",
        type=int,
        default=8000,
        help="HTTP 服务端口，默认 8000",
    )
    parser.add_argument(
        "--origin",
        type=origin_arg,
        help="不用 ESP32 测试时手动给起点：纬度,经度（例如 40.8075,-73.9626）",
    )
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

    if args.serve and args.origin:
        parser.error("--serve 时起点由 ESP32 发送，不需要 --origin")
    if not args.serve and not args.origin:
        parser.error("不用 --serve 时需要 --origin 纬度,经度（正常使用时起点由 ESP32 发送）")

    api_key = get_api_key()
    timing = {}

    # 语音转文字，或直接使用 --text 输入
    if args.text:
        asr = {
            "text": args.text,
            "source": "text_input",
        }
    else:
        from asr import load_model, transcribe

        start_time = time.time()
        model, device = load_model(args.device)
        timing["model_load_s"] = round(time.time() - start_time, 2)

        asr = transcribe(model, args.audio)
        asr.update(
            {
                "source": "audio",
                "audio_file": args.audio,
                "device": device,
            }
        )
        timing["asr_s"] = asr.pop("asr_time_s", None)

    # 提取目的地关键词；地点搜索要等拿到起点（GPS）之后再做
    query = extract_destination(asr["text"])
    navigator = Navigator(
        asr,
        query,
        api_key,
        off_route_m=args.off_route_m,
        language=args.language,
        timing=timing,
    )

    if not args.serve:
        result = navigator.update(args.origin)
        print(json.dumps(result, ensure_ascii=False, indent=2))
        if args.output:
            save_json(result, args.output)
            print("JSON 已保存到:", args.output)
        return

    print("识别结果:", asr["text"])
    print("目的地关键词:", query)

    JsonHandler.navigator = navigator
    JsonHandler.output_path = args.output
    server = ThreadingHTTPServer(
        ("0.0.0.0", args.port),
        JsonHandler
    )

    print("HTTP 服务已启动，等待 ESP32 发送 GPS")
    print(f"ESP32 请求: http://<电脑的局域网 IP>:{args.port}/json?lat=纬度&lng=经度")
    print("按 Ctrl+C 停止 HTTP 服务")

    try:
        server.serve_forever()
    except KeyboardInterrupt:
        print("\nHTTP 服务已停止")
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
