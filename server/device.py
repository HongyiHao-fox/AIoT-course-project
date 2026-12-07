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


def with_trip(message, trip):
    """App 按 trip（每个目的地一个）丢掉旧行程的消息"""
    if trip:
        message["trip"] = trip
    return message


def dest_message(result, trip=None):
    """目的地找到了没有"""
    destination = result.get("destination")
    if destination:
        return with_trip({"t": "dest", "status": "ok", "name": short(destination["name"])}, trip)
    return with_trip(
        {"t": "dest", "status": result.get("status"), "query": short(result.get("query"))}, trip
    )


def nav_message(result, trip=None):
    """把云端的完整路线变成一条短指令：现在怎么走、多少米后做什么。

    带 trip、route（偏航重算会换）和 step（第几步），App 按它们去重播报。"""
    status = result.get("status")
    if status != "ok":
        return with_trip({"t": "nav", "status": status}, trip)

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
        return with_trip({"t": "nav", "status": "arrived", "name": short(destination["name"])}, trip)

    if not steps:
        return with_trip({"t": "nav", "status": "route_not_found"}, trip)

    # progress 由 Navigator 算出：现在走到第几步、沿路线到下一个转弯还有多少米
    progress = result.get("progress") or {}
    index = min(max(int(progress.get("step", 0)), 0), len(steps) - 1)
    current = steps[index]
    if "to_next_m" in progress:
        in_m = progress["to_next_m"]
    else:
        end = current.get("end") or {}
        if "latitude" in end and "longitude" in end:
            in_m = haversine_m(origin, (end["latitude"], end["longitude"]))
        else:
            in_m = current.get("distance_m", 0)

    message = with_trip({
        "t": "nav",
        "status": "ok",
        "route": result.get("route_id", 0),
        "step": index,
        "now": short(current.get("instruction")),
        "in_m": round(in_m),
        "left_m": round(progress.get("left_m", result["route"].get("distance_m", 0))),
    }, trip)
    # Google 的提示，例如 "Take the stairs"（走楼梯），对视障用户很重要
    note = notes_text(current)
    if note:
        message["note"] = note
    if index + 1 < len(steps):
        following = steps[index + 1]
        message["maneuver"] = following.get("maneuver") or "STRAIGHT"
        message["next"] = short(following.get("instruction"))
        next_note = notes_text(following)
        if next_note:
            message["next_note"] = next_note
    else:
        message["maneuver"] = "ARRIVE"
        message["next"] = short(destination["name"])
    return message


def notes_text(step):
    """一步里 Google 给的附加提示，合成一句"""
    notes = [note.strip() for note in step.get("notes") or [] if note and note.strip()]
    return short("; ".join(notes)) if notes else None
