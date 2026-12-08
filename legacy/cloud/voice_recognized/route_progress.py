import math

EARTH_RADIUS_M = 6371000.0
# Limit forward lookahead to avoid skipping ahead when the route loops back.
LOOKAHEAD_STEPS = 3


def haversine_m(a, b):
    lat1, lng1 = map(math.radians, a)
    lat2, lng2 = map(math.radians, b)
    h = (
        math.sin((lat2 - lat1) / 2) ** 2
        + math.cos(lat1) * math.cos(lat2) * math.sin((lng2 - lng1) / 2) ** 2
    )
    return 2 * EARTH_RADIUS_M * math.asin(math.sqrt(h))


def decode_polyline(encoded):
    points = []
    index = lat = lng = 0
    while index < len(encoded):
        for is_lng in (False, True):
            shift = result = 0
            while True:
                byte = ord(encoded[index]) - 63
                index += 1
                result |= (byte & 0x1F) << shift
                shift += 5
                if byte < 0x20:
                    break
            delta = ~(result >> 1) if result & 1 else result >> 1
            if is_lng:
                lng += delta
            else:
                lat += delta
        points.append((lat / 1e5, lng / 1e5))
    return points


def _latlng(point):
    if isinstance(point, dict) and "latitude" in point and "longitude" in point:
        return (point["latitude"], point["longitude"])
    if isinstance(point, (list, tuple)) and len(point) == 2:
        return (point[0], point[1])
    return None


def _to_xy(point, center):
    """Project to a local plane in meters; this is accurate enough over a few kilometers."""
    x = math.radians(point[1] - center[1]) * math.cos(math.radians(center[0])) * EARTH_RADIUS_M
    y = math.radians(point[0] - center[0]) * EARTH_RADIUS_M
    return x, y


def _project_origin(a, b):
    """Return the distance from the origin to segment ab and t, the closest point's position along the segment (0...1)."""
    dx, dy = b[0] - a[0], b[1] - a[1]
    length2 = dx * dx + dy * dy
    t = 0.0 if length2 == 0 else max(0.0, min(1.0, -(a[0] * dx + a[1] * dy) / length2))
    return math.hypot(a[0] + t * dx, a[1] + t * dy), t


class RouteTracker:
    """Track the current route step, distance to the next turn, and distance from the route based on the current position."""

    def __init__(self, steps, route_origin):
        self.paths = []
        previous = tuple(route_origin)
        for step in steps:
            points = [p for p in (_latlng(p) for p in step.get("polyline") or []) if p]
            if len(points) < 2:
                # Fall back to a straight line between the step's start and end when no polyline is available.
                start = _latlng(step.get("start")) or previous
                end = _latlng(step.get("end")) or start
                points = [start, end]
            self.paths.append(points)
            previous = points[-1]
        self.segment_lengths = [
            [haversine_m(points[k], points[k + 1]) for k in range(len(points) - 1)]
            for points in self.paths
        ]
        self.step_lengths = [sum(lengths) for lengths in self.segment_lengths]
        self.current = 0

    def locate(self, position, snap_m):
        """Return progress fields:
        step: current step index (starting at 0); to_next_m: route distance to the end of this step (next turn);
        left_m: remaining route distance; off_route_m: distance from the route.
        Do not advance the step when farther than snap_m from the route, to avoid GPS jumps corrupting progress.
        """
        position = tuple(position)
        best = None  # (distance, step index, segment index, t)
        last = min(len(self.paths), self.current + 1 + LOOKAHEAD_STEPS)
        for i in range(self.current, last):
            points = self.paths[i]
            for k in range(len(points) - 1):
                distance, t = _project_origin(_to_xy(points[k], position), _to_xy(points[k + 1], position))
                # At a turn, equal distances keep the tracker on the earlier step ("turn left in 0 m").
                if best is None or distance < best[0]:
                    best = (distance, i, k, t)

        off_route_m, step, segment, t = best
        if off_route_m > snap_m:
            # Keep the current step and estimate distance as a straight line when off route.
            step = self.current
            to_next = haversine_m(position, self.paths[step][-1])
        else:
            self.current = step
            lengths = self.segment_lengths[step]
            to_next = (1 - t) * lengths[segment] + sum(lengths[segment + 1 :])
        left = to_next + sum(self.step_lengths[step + 1 :])
        return {
            "step": step,
            "to_next_m": round(to_next, 1),
            "left_m": round(left, 1),
            "off_route_m": round(off_route_m, 1),
        }
