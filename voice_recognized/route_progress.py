import math

EARTH_RADIUS_M = 6371000.0
# 每次最多往前看几步：避免路线绕回来时一下子跳到很后面的步骤
LOOKAHEAD_STEPS = 3


def haversine_m(a, b):
    """两个 (lat, lng) 之间的距离，单位米"""
    lat1, lng1 = map(math.radians, a)
    lat2, lng2 = map(math.radians, b)
    h = (
        math.sin((lat2 - lat1) / 2) ** 2
        + math.cos(lat1) * math.cos(lat2) * math.sin((lng2 - lng1) / 2) ** 2
    )
    return 2 * EARTH_RADIUS_M * math.asin(math.sqrt(h))


def decode_polyline(encoded):
    """Google 的编码折线 → [(lat, lng), ...]"""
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
    """以 center 为原点的平面坐标（米），几公里内足够准"""
    x = math.radians(point[1] - center[1]) * math.cos(math.radians(center[0])) * EARTH_RADIUS_M
    y = math.radians(point[0] - center[0]) * EARTH_RADIUS_M
    return x, y


def _project_origin(a, b):
    """原点到线段 ab 的最近点：返回 (距离, t)，t 是最近点在线段上的位置（0~1）"""
    dx, dy = b[0] - a[0], b[1] - a[1]
    length2 = dx * dx + dy * dy
    t = 0.0 if length2 == 0 else max(0.0, min(1.0, -(a[0] * dx + a[1] * dy) / length2))
    return math.hypot(a[0] + t * dx, a[1] + t * dy), t


class RouteTracker:
    """像导航 App 一样：根据当前位置判断走到了路线的第几步、离下一个转弯还有多远、是否偏离路线。"""

    def __init__(self, steps, route_origin):
        self.paths = []
        previous = tuple(route_origin)
        for step in steps:
            points = [p for p in (_latlng(p) for p in step.get("polyline") or []) if p]
            if len(points) < 2:
                # 没有折线时用这一步的起点和终点连成直线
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
        """返回进度 dict：
        step：当前在第几步（从 0 开始）；to_next_m：沿路线到这一步终点（下一个转弯）还有多少米；
        left_m：全程还剩多少米；off_route_m：离路线多远。
        离路线超过 snap_m 时不前进步骤（防止 GPS 乱跳把进度带偏）。
        """
        position = tuple(position)
        best = None  # (距离, 第几步, 第几段, t)
        last = min(len(self.paths), self.current + 1 + LOOKAHEAD_STEPS)
        for i in range(self.current, last):
            points = self.paths[i]
            for k in range(len(points) - 1):
                distance, t = _project_origin(_to_xy(points[k], position), _to_xy(points[k + 1], position))
                # 正好在转弯点上时两步一样近，留在前一步（"0 米后左转"）
                if best is None or distance < best[0]:
                    best = (distance, i, k, t)

        off_route_m, step, segment, t = best
        if off_route_m > snap_m:
            # 偏离路线：步骤不动，距离用直线估计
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
