import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent))

import nav_server  # noqa: E402
from route_progress import RouteTracker, decode_polyline, haversine_m  # noqa: E402

START = (40.8075, -73.9626)
LAT_PER_M = 1 / 111195
LNG_PER_M = 1 / 84199  # Longitude degrees per meter near New York.


def offset(point, north_m=0.0, east_m=0.0):
    return (point[0] + north_m * LAT_PER_M, point[1] + east_m * LNG_PER_M)


# L-shaped route: 50 m north, then turn right and continue 50 m east.
CORNER = offset(START, north_m=50)
END = offset(CORNER, east_m=50)
STEPS = [
    {
        "maneuver": "DEPART",
        "instruction": "向北出发",
        "polyline": [list(START), list(offset(START, north_m=25)), list(CORNER)],
        "notes": [],
    },
    {
        "maneuver": "TURN_RIGHT",
        "instruction": "右转",
        "polyline": [list(CORNER), list(END)],
        "notes": ["走楼梯"],
    },
]


def test_decode_polyline_google_example():
    # Example from Google's documentation.
    points = decode_polyline("_p~iF~ps|U_ulLnnqC_mqNvxq`@")
    assert points == [(38.5, -120.2), (40.7, -120.95), (43.252, -126.453)]


def test_progress_counts_down_then_switches_step_after_corner():
    tracker = RouteTracker(STEPS, START)
    first = tracker.locate(offset(START, north_m=10), snap_m=25)
    assert first["step"] == 0
    assert first["to_next_m"] == pytest.approx(40, abs=1)
    assert first["left_m"] == pytest.approx(90, abs=1)

    near_corner = tracker.locate(offset(START, north_m=48), snap_m=25)
    assert near_corner["step"] == 0 and near_corner["to_next_m"] == pytest.approx(2, abs=1)

    after_turn = tracker.locate(offset(CORNER, east_m=10), snap_m=25)
    assert after_turn["step"] == 1
    assert after_turn["to_next_m"] == pytest.approx(40, abs=1)
    assert after_turn["off_route_m"] < 1


def test_gps_noise_beside_the_path_stays_on_route():
    tracker = RouteTracker(STEPS, START)
    progress = tracker.locate(offset(START, north_m=20, east_m=8), snap_m=25)
    assert progress["step"] == 0
    assert progress["off_route_m"] == pytest.approx(8, abs=1)


def test_far_away_fix_does_not_move_progress():
    tracker = RouteTracker(STEPS, START)
    tracker.locate(offset(START, north_m=10), snap_m=25)
    wild = tracker.locate(offset(END, north_m=80), snap_m=25)      # GPS jumps far away.
    assert wild["off_route_m"] > 25
    assert wild["step"] == 0      # The tracker does not advance to the next step.


def test_steps_without_polyline_use_start_and_end():
    steps = [
        {"instruction": "a", "end": {"latitude": CORNER[0], "longitude": CORNER[1]}},
        {"instruction": "b", "end": {"latitude": END[0], "longitude": END[1]}},
    ]
    tracker = RouteTracker(steps, START)
    assert tracker.locate(offset(CORNER, east_m=20), snap_m=25)["step"] == 1


@pytest.fixture
def google(monkeypatch):
    calls = {"routes": 0, "languages": []}

    def search_place(query, origin, api_key, language=None):
        calls["languages"].append(language)
        return {"name": "终点", "address": "", "place_id": "x", "lat": END[0], "lng": END[1]}

    def walk_route(origin, destination, api_key, language=None):
        calls["routes"] += 1
        calls["languages"].append(language)
        return {"distance_m": 100, "duration": "80s", "steps": STEPS}

    monkeypatch.setattr(nav_server, "search_place", search_place)
    monkeypatch.setattr(nav_server, "walk_route", walk_route)
    return calls


def test_navigator_asks_google_once_for_a_whole_walk(google):
    nav = nav_server.Navigator({"text": "x"}, "终点", "key")
    for north in range(0, 50, 5):
        nav.update(offset(START, north_m=north), accuracy_m=5)
    for east in range(0, 40, 5):
        result = nav.update(offset(CORNER, east_m=east), accuracy_m=5)
    assert google["routes"] == 1
    assert result["progress"]["step"] == 1
    assert result["route_cached"] is True
    assert google["languages"] == ["en-US", "en-US"]
    assert result["route_id"] == 1


def test_navigator_reroutes_only_after_two_off_route_fixes(google):
    nav = nav_server.Navigator({"text": "x"}, "终点", "key")
    nav.update(START)
    lost = offset(START, east_m=-100)
    nav.update(lost)
    assert google["routes"] == 1
    result = nav.update(lost)
    assert google["routes"] == 2
    assert result["route_cached"] is False
    assert result["route_id"] == 2


def test_poor_gps_accuracy_widens_off_route_limit(google):
    nav = nav_server.Navigator({"text": "x"}, "终点", "key")
    nav.update(START)
    drifted = offset(START, north_m=20, east_m=-40)      # 40 meters from the route.
    nav.update(drifted, accuracy_m=50)      # At ±50 m accuracy, the threshold is relaxed to 75 m.
    nav.update(drifted, accuracy_m=50)
    assert google["routes"] == 1


def test_haversine_sanity():
    assert haversine_m(START, offset(START, north_m=100)) == pytest.approx(100, abs=0.5)
