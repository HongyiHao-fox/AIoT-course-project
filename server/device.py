from nav_server import haversine_m

# 离目的地小于这个距离（米）就算到达
ARRIVE_M = 15.0
# 发给 ESP32 的文字最长多少个字符（蓝牙一次只能传一百多个字节）
MAX_TEXT = 120


def short(text):
    text = (text or "").strip()
    return text if len(text) <= MAX_TEXT else text[: MAX_TEXT - 3] + "..."


def heard_message(asr):
    """语音识别听到的话"""
    return {"t": "heard", "text": short(asr.get("text"))}


def dest_message(result):
    """目的地找到了没有"""
    destination = result.get("destination")
    if destination:
        return {"t": "dest", "status": "ok", "name": short(destination["name"])}
    return {"t": "dest", "status": result.get("status"), "query": short(result.get("query"))}


def nav_message(result):
    """把云端的完整路线变成一条短指令：现在怎么走、多少米后做什么。"""
    status = result.get("status")
    if status != "ok":
        return {"t": "nav", "status": status}

    origin = (result["origin"]["lat"], result["origin"]["lng"])
    destination = result["destination"]
    steps = result["route"]["steps"]

    # 到达：离地点坐标近，或者离路线终点近。
    # 路线终点在路边，地点坐标可能在建筑里面，两者能差二三十米（例如 Butler Library 差 25 米）。
    targets = [(destination["lat"], destination["lng"])]
    route_end = (steps[-1].get("end") or {}) if steps else {}
    if "latitude" in route_end and "longitude" in route_end:
        targets.append((route_end["latitude"], route_end["longitude"]))
    if min(haversine_m(origin, target) for target in targets) <= ARRIVE_M:
        return {"t": "nav", "status": "arrived", "name": short(destination["name"])}

    if not steps:
        return {"t": "nav", "status": "route_not_found"}

    first = steps[0]
    end = first.get("end") or {}
    if "latitude" in end and "longitude" in end:
        # 路线可能是几十米前算的，用当前位置到这一段终点的距离更准
        in_m = haversine_m(origin, (end["latitude"], end["longitude"]))
    else:
        in_m = first.get("distance_m", 0)

    message = {
        "t": "nav",
        "status": "ok",
        "now": short(first.get("instruction")),
        "in_m": round(in_m),
        "left_m": result["route"].get("distance_m", 0),
    }
    if len(steps) > 1:
        message["maneuver"] = steps[1].get("maneuver") or "STRAIGHT"
        message["next"] = short(steps[1].get("instruction"))
    else:
        message["maneuver"] = "ARRIVE"
        message["next"] = short(destination["name"])
    return message
