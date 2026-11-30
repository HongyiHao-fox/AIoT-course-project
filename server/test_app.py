import sys
from pathlib import Path

import pytest
import requests
from fastapi.testclient import TestClient

sys.path.insert(0, str(Path(__file__).resolve().parent))

import app as cloud  # noqa: E402
import nav_server  # noqa: E402
from device import short  # noqa: E402

START = {"t": "gps", "lat": 40.8075, "lng": -73.9626}
BUTLER = {
    "name": "Butler Library",
    "address": "535 W 114th St, New York, NY 10027, USA",
    "place_id": "fake",
    "lat": 40.80636,
    "lng": -73.96319,
}
ROUTE = {
    "distance_m": 242,
    "duration": "191s",
    "steps": [
        {
            "step": 1,
            "maneuver": "DEPART",
            "instruction": "Head northwest",
            "distance_m": 29,
            "end": {"latitude": 40.807606, "longitude": -73.9629179},
        },
        {
            "step": 2,
            "maneuver": "TURN_LEFT",
            "instruction": "Turn left toward W 114th St",
            "distance_m": 166,
            "end": {"latitude": 40.8064, "longitude": -73.9631},
        },
    ],
}


@pytest.fixture
def google(monkeypatch):
    """假的 Google Places / Routes，不联网、不花钱。"""
    calls = {"places": 0, "routes": 0, "fail": False}

    def search_place(query, origin, api_key):
        calls["places"] += 1
        return dict(BUTLER) if "butler" in query.lower() else None

    def walk_route(origin, destination, api_key):
        if calls["fail"]:
            raise requests.HTTPError("403 Client Error: Forbidden")
        calls["routes"] += 1
        return ROUTE

    monkeypatch.setattr(nav_server, "search_place", search_place)
    monkeypatch.setattr(nav_server, "walk_route", walk_route)
    return calls


@pytest.fixture
def heard():
    """假的语音识别结果，测试里可以改"""
    return {"text": "Take me to the Butler Library"}


@pytest.fixture
def client(google, heard, monkeypatch):
    state = cloud.CloudState("dummy-key")
    monkeypatch.setattr(
        state, "recognize", lambda data: ({"text": heard["text"], "language": "en"}, {"asr_s": 0.1})
    )
    return TestClient(cloud.create_app(state))


def send(client, msg):
    response = client.post("/api/device/message", json=msg)
    assert response.status_code == 200, response.text
    return response.json()["to_device"]


def send_audio(client):
    response = client.post("/api/device/audio", content=b"RIFF-fake-wav", headers={"Content-Type": "audio/wav"})
    assert response.status_code == 200, response.text
    return response.json()["to_device"]


def test_gps_before_destination(client):
    assert send(client, START) == [{"t": "nav", "status": "no_destination"}]


def test_audio_sets_destination_and_returns_instruction(client, google):
    send(client, START)
    heard_msg, dest, nav = send_audio(client)
    assert heard_msg == {"t": "heard", "text": "Take me to the Butler Library"}
    assert dest == {"t": "dest", "status": "ok", "name": "Butler Library"}
    assert nav["status"] == "ok"
    assert nav["now"] == "Head northwest"
    assert nav["maneuver"] == "TURN_LEFT"
    assert nav["next"] == "Turn left toward W 114th St"
    assert 20 <= nav["in_m"] <= 40
    assert nav["left_m"] == 242
    assert google == {"places": 1, "routes": 1, "fail": False}


def test_destination_before_gps_is_announced_once(client):
    _, dest, nav = send_audio(client)
    assert dest["status"] == "waiting_for_gps"
    assert nav == {"t": "nav", "status": "waiting_for_gps"}

    first = send(client, START)
    assert [m["t"] for m in first] == ["dest", "nav"]
    assert first[0]["name"] == "Butler Library"

    again = send(client, START)
    assert [m["t"] for m in again] == ["nav"]


def test_arrived_near_destination(client):
    send(client, START)
    send_audio(client)
    (nav,) = send(client, {"t": "gps", "lat": BUTLER["lat"], "lng": BUTLER["lng"]})
    assert nav == {"t": "nav", "status": "arrived", "name": "Butler Library"}


def test_arrived_at_route_end_far_from_place_point(client, monkeypatch):
    # 真实情况：Google 的路线终点在 W 114th St 路边，离 Butler Library 的地点坐标 25 米
    end_on_street = {"latitude": 40.806163, "longitude": -73.963337}
    route = {**ROUTE, "steps": [*ROUTE["steps"], {**ROUTE["steps"][1], "end": end_on_street}]}
    monkeypatch.setattr(nav_server, "walk_route", lambda origin, destination, api_key: route)
    send(client, START)
    send_audio(client)
    (nav,) = send(client, {"t": "gps", "lat": end_on_street["latitude"], "lng": end_on_street["longitude"]})
    assert nav["status"] == "arrived"


def test_place_not_found(client):
    send(client, START)
    _, dest, nav = send(client, {"t": "dest_text", "text": "Take me to Nowhere Land"})
    assert dest == {"t": "dest", "status": "place_not_found", "query": "Nowhere Land"}
    assert nav == {"t": "nav", "status": "place_not_found"}


def test_no_speech_is_not_understood(client, heard):
    heard["text"] = ""
    assert send_audio(client) == [
        {"t": "heard", "text": ""},
        {"t": "dest", "status": "not_understood"},
    ]


def test_bad_gps_and_unknown_type(client):
    response = client.post("/api/device/message", json={"t": "gps", "lat": 0, "lng": 0})
    assert response.status_code == 400
    assert response.json()["status"] == "error"
    assert client.post("/api/device/message", json={"t": "lidar", "m": 3.4}).json() == {
        "to_device": [],
        "ignored": "lidar",
    }


def test_google_failure_is_502(client, google):
    send(client, {"t": "dest_text", "text": "Butler Library"})
    google["fail"] = True
    response = client.post("/api/device/message", json=START)
    assert response.status_code == 502


def test_token(google):
    c = TestClient(cloud.create_app(cloud.CloudState("dummy-key"), token="secret"))
    assert c.post("/api/device/message", json=START).status_code == 401
    ok = c.post("/api/device/message", json=START, headers={"X-Device-Token": "secret"})
    assert ok.status_code == 200


def test_long_text_is_shortened():
    assert len(short("x" * 500)) == 120
