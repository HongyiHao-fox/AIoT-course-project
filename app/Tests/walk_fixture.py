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

    gps(ORIGIN, "Start, no destination yet")
    out.append({"t": 1.0, "kind": "dest", "text": "Take me to Butler Library", "label": "Set destination"})
    for k in range(1, 31):
        gps(offset(ORIGIN, north=2.8 * k), "Walking straight" if k != 29 else "Near the first corner (19 m left)")
    for _ in range(4):
        gps(offset(ORIGIN, north=84.0), "Standing still")
    gps(offset(ORIGIN, north=40, east=60), "Poor accuracy (±120 m)", acc=120)
    gps(offset(ORIGIN, north=84.0), "Too old (30 s ago)", age=30)
    out.append({"t": round(clock[0], 1), "kind": "gps", "lat": 0.0, "lng": 0.0, "acc": 5, "age": 0,
                "label": "Invalid coordinates 0,0"})
    clock[0] += 2
    for north in (86.8, 89.6, 92.4, 95.2, 98.0):
        gps(offset(ORIGIN, north=north), "Walking straight")
    gps(offset(CORNER_1, north=1.5, east=0.5), "GPS drift near the first corner")
    gps(offset(CORNER_1, north=-1.0, east=-1.5), "Past the first corner")
    gps(offset(CORNER_1, north=1.5, east=0.5), "GPS drift back across the corner")
    for k in range(2, 29):
        gps(offset(CORNER_1, east=-2.8 * k), "Walking the second leg" if k != 22 else "Near the second corner (18 m left)")
    gps(offset(CORNER_2, north=1.0, east=0.5), "GPS drift near the second corner")
    for k in range(1, 18):
        gps(offset(CORNER_2, north=-2.8 * k), "Walking the third leg" if k != 17 else "Arrived (12 m from the destination)")
    gps(offset(CORNER_2, north=-50, east=-3), "Still walking after arrival")
    gps(offset(CORNER_2, north=-40, east=6), "Still walking after arrival")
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
    parser = argparse.ArgumentParser(description="Generate the walking test (fake Google place and route)")
    parser.add_argument("output")
    args = parser.parse_args()
    fixture = {"place": PLACE, "route": ROUTE, "events": mark_usable(events())}
    Path(args.output).write_text(json.dumps(fixture, ensure_ascii=False, indent=1))


if __name__ == "__main__":
    main()
