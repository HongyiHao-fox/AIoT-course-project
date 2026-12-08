import math
import os
import re
import sys
import threading
import time
from pathlib import Path

import requests


SRC_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SRC_DIR))

from route_progress import RouteTracker, decode_polyline  # noqa: E402

SEARCH_RADIUS_M = 2000.0
# Consider the user off-route beyond this distance; relax the threshold to 1.5x when GPS accuracy is poor.
DEFAULT_OFF_ROUTE_M = 25.0
# Require consecutive off-route fixes before replanning to avoid unnecessary Google requests from GPS jumps.
OFF_ROUTE_READINGS = 2
# Language for navigation instructions and place names; the app speaks English (en-US).
DEFAULT_LANGUAGE = "en-US"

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
    """Validate GPS coordinates and return (lat, lng), or raise ValueError if invalid."""
    if lat is None or lng is None:
        raise ValueError("Missing GPS coordinates")
    try:
        lat, lng = float(lat), float(lng)
    except ValueError:
        raise ValueError("lat and lng must be numbers") from None
    if not (-90 <= lat <= 90 and -180 <= lng <= 180):
        raise ValueError("GPS coordinates out of range")
    if lat == 0 and lng == 0:
        # Many GPS libraries return 0,0 before a fix is available.
        raise ValueError("GPS has no fix yet (received 0,0)")
    return lat, lng


def haversine_m(a, b):
    """Return the distance in meters between two (lat, lng) coordinates."""
    lat1, lng1 = map(math.radians, a)
    lat2, lng2 = map(math.radians, b)
    h = (
        math.sin((lat2 - lat1) / 2) ** 2
        + math.cos(lat1) * math.cos(lat2) * math.sin((lng2 - lng1) / 2) ** 2
    )
    return 2 * 6371000.0 * math.asin(math.sqrt(h))


def extract_destination(text):
    """Remove common navigation prefixes from recognized speech."""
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
    """Search near origin and return the first place with coordinates."""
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
        # Skip places without coordinates because they cannot be routed to.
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
                    # Preserve each step's geometry to track progress and detect off-route movement.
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
    """Store the destination and track route progress from GPS; request a new route only when off-route."""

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
        self._lock = threading.Lock()  # Ensure concurrent requests make only one Google call.
        self._searched = False
        self._destination = None
        self._route = None
        self._route_origin = None
        self._tracker = None
        self._off_route_count = 0
        # Increment for each new route, including off-route recalculations, so the app can detect route changes.
        self.route_id = 0

    def update(self, origin, accuracy_m=None):
        """Return result JSON for the current GPS fix; accuracy_m is optional and measured in meters."""
        with self._lock:
            # Search for a place on the first GPS fix using its location bias; do not repeat the search.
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
                # Relax off-route detection for inaccurate GPS to avoid replanning due to signal drift.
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
                    if steps:
                        self.route_id += 1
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
                "route_id": self.route_id,
                # True means no Google route request was made; the existing route was reused.
                "route_cached": route_cached,
                # Current step, distance to the next turn, and distance from route (see route_progress.py).
                "progress": progress,
                "timing": dict(self.timing),
            }

    def _needs_route(self, origin):
        if self._route is not None:
            return self._off_route_count >= OFF_ROUTE_READINGS
        # If no route exists (or the previous search failed), retry only after moving far enough to avoid a request for every GPS fix.
        return (
            self._route_origin is None
            or haversine_m(origin, self._route_origin) >= self.off_route_m
        )
