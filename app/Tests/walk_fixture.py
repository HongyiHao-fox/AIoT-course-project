import argparse
import json
import math
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(ROOT / "server"))

from fastapi.testclient import TestClient  # noqa: E402

import app as cloud  # noqa: E402
import nav_server  # noqa: E402

# 和 App 的 FixFilter 一样：精度差于 65 米、旧于 10 秒、坐标无效的定位不用
MAX_ACCURACY_M = 65
MAX_AGE_S = 10
ORIGIN = (40.8000, -73.9600)


def offset(point, north=0.0, east=0.0):
    lat, lng = point
    return (lat + north / 111_320, lng + east / (111_320 * math.cos(math.radians(lat))))


CORNER_1 = offset(ORIGIN, north=100)
CORNER_2 = offset(CORNER_1, east=-80)
END = offset(CORNER_2, north=-60)
PLACE_POINT = offset(END, east=-5)
PLACE = {"name": "Butler Library", "lat": PLACE_POINT[0], "lng": PLACE_POINT[1]}


def leg(maneuver, instruction, start, end, notes=()):
    return {
        "maneuver": maneuver,
        "instruction": instruction,
        "notes": list(notes),
        "distance_m": round(nav_server.haversine_m(start, end)),
        "start": {"latitude": start[0], "longitude": start[1]},
        "end": {"latitude": end[0], "longitude": end[1]},
        "polyline": [list(start), list(end)],
    }


# 直行 100 米，连续两个左转（Google 给的文字完全一样），第二个左转后有楼梯，最后到达
ROUTE = {
    "distance_m": 240,
    "duration": "180s",
    "steps": [
        leg("DEPART", "Head north on Broadway", ORIGIN, CORNER_1),
        leg("TURN_LEFT", "Turn left", CORNER_1, CORNER_2),
        leg("TURN_LEFT", "Turn left", CORNER_2, END, notes=["Take the stairs"]),
    ],
}


def events():
    """每 2 秒一个 GPS（步行 1.4 米/秒，每次 2.8 米），第 1 秒设置目的地。"""
    out = []
    clock = [0.0]

    def gps(point, label="", acc=5, age=0):
        out.append({"t": round(clock[0], 1), "kind": "gps", "lat": round(point[0], 7),
                    "lng": round(point[1], 7), "acc": acc, "age": age, "label": label})
        clock[0] += 2

    gps(ORIGIN, "起点，还没有目的地")
    out.append({"t": 1.0, "kind": "dest", "text": "Take me to Butler Library", "label": "设置目的地"})
    for k in range(1, 31):
        gps(offset(ORIGIN, north=2.8 * k), "直行" if k != 29 else "接近第一个路口（剩 19 米）")
    for _ in range(4):
        gps(offset(ORIGIN, north=84.0), "原地停留")
    gps(offset(ORIGIN, north=40, east=60), "精度不足（±120 米）", acc=120)
    gps(offset(ORIGIN, north=84.0), "过旧（30 秒前）", age=30)
    out.append({"t": round(clock[0], 1), "kind": "gps", "lat": 0.0, "lng": 0.0, "acc": 5, "age": 0,
                "label": "无效坐标 0,0"})
    clock[0] += 2
    for north in (86.8, 89.6, 92.4, 95.2, 98.0):
        gps(offset(ORIGIN, north=north), "直行")
    gps(offset(CORNER_1, north=1.5, east=0.5), "路口附近漂移")
    gps(offset(CORNER_1, north=-1.0, east=-1.5), "转过第一个路口")
    gps(offset(CORNER_1, north=1.5, east=0.5), "漂移回路口另一侧")
    for k in range(2, 29):
        gps(offset(CORNER_1, east=-2.8 * k), "沿第二段走" if k != 22 else "接近第二个路口（剩 18 米）")
    gps(offset(CORNER_2, north=1.0, east=0.5), "第二个路口附近漂移")
    for k in range(1, 18):
        gps(offset(CORNER_2, north=-2.8 * k), "沿第三段走" if k != 17 else "到达（离终点 12 米）")
    gps(offset(CORNER_2, north=-50, east=-3), "到达后继续走")
    gps(offset(CORNER_2, north=-40, east=6), "到达后继续走")
    return sorted(out, key=lambda e: e["t"])


def usable(event):
    lat, lng = event["lat"], event["lng"]
    if not (-90 <= lat <= 90 and -180 <= lng <= 180) or (lat == 0 and lng == 0):
        return False
    return event["acc"] <= MAX_ACCURACY_M and event["age"] <= MAX_AGE_S


def cloud_replies(timeline):
    """把同一条轨迹发给云端（server/app.py，假的 Google），记下每一步回给 App 的消息。"""
    nav_server.search_place = lambda query, origin, api_key, language=None: dict(PLACE)
    nav_server.walk_route = lambda origin, destination, api_key, language=None: ROUTE
    client = TestClient(cloud.create_app(cloud.CloudState("dummy-key")))
    for event in timeline:
        if event["kind"] == "dest":
            message = {"t": "dest_text", "text": event["text"]}
        elif usable(event):
            message = {"t": "gps", "lat": event["lat"], "lng": event["lng"], "acc": event["acc"]}
        else:
            event["cloud"] = None
            continue
        response = client.post("/api/device/message", json=message)
        response.raise_for_status()
        event["cloud"] = response.json()["to_device"]
    return timeline


def main():
    parser = argparse.ArgumentParser(description="生成步行测试轨迹，以及云端对它的回复")
    parser.add_argument("output")
    args = parser.parse_args()
    fixture = {"place": PLACE, "route": ROUTE, "events": cloud_replies(events())}
    Path(args.output).write_text(json.dumps(fixture, ensure_ascii=False, indent=1))


if __name__ == "__main__":
    main()
