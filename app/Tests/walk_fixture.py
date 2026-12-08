import argparse
import json
import math
from pathlib import Path

# Match the app's FixFilter: reject fixes worse than 65 m accuracy, older than 10 s, or with invalid coordinates.
MAX_ACCURACY_M = 65
MAX_AGE_S = 10
ORIGIN = (40.8000, -73.9600)


def haversine_m(a, b):
    lat1, lng1 = map(math.radians, a)
    lat2, lng2 = map(math.radians, b)
    h = math.sin((lat2 - lat1) / 2) ** 2 + math.cos(lat1) * math.cos(lat2) * math.sin((lng2 - lng1) / 2) ** 2
    return 2 * 6371000.0 * math.asin(math.sqrt(h))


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
        "distance_m": round(haversine_m(start, end)),
        "start": {"latitude": start[0], "longitude": start[1]},
        "end": {"latitude": end[0], "longitude": end[1]},
        "polyline": [list(start), list(end)],
    }


# Walk 100 m, make two consecutive left turns with identical Google text, take stairs after the second turn, then arrive.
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
    """Generate GPS fixes every 2 seconds at 1.4 m/s (2.8 m per fix); set the destination at 1 second."""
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


def mark_usable(timeline):
    # Independently validate each fix here and compare the result with the app's FixFilter.
    for event in timeline:
        if event["kind"] == "gps":
            event["usable"] = usable(event)
    return timeline


def main():
    parser = argparse.ArgumentParser(description="生成步行测试轨迹（假的 Google 地点和路线）")
    parser.add_argument("output")
    args = parser.parse_args()
    fixture = {"place": PLACE, "route": ROUTE, "events": mark_usable(events())}
    Path(args.output).write_text(json.dumps(fixture, ensure_ascii=False, indent=1))


if __name__ == "__main__":
    main()
