from nav_server import haversine_m

# Consider the user arrived within this distance of the destination, in meters.
ARRIVE_M = 15.0
# Maximum text length sent to the ESP32; a Bluetooth packet carries only a little over 100 bytes.
MAX_TEXT = 120


def short(text):
    text = (text or "").strip()
    return text if len(text) <= MAX_TEXT else text[: MAX_TEXT - 3] + "..."


def heard_message(asr):
    """Speech recognized from the recording."""
    return {"t": "heard", "text": short(asr.get("text"))}


def with_trip(message, trip):
    """Trip ID used by the app to discard messages from older trips."""
    if trip:
        message["trip"] = trip
    return message


def dest_message(result, trip=None):
    """Whether the destination was found."""
    destination = result.get("destination")
    if destination:
        return with_trip({"t": "dest", "status": "ok", "name": short(destination["name"])}, trip)
    return with_trip(
        {"t": "dest", "status": result.get("status"), "query": short(result.get("query"))}, trip
    )


def nav_message(result, trip=None):
    """Condense a full cloud route into a short instruction describing what to do and when.
    Include trip, route (changes after off-route recalculation), and step IDs for announcement deduplication."""
    status = result.get("status")
    if status != "ok":
        return with_trip({"t": "nav", "status": status}, trip)

    origin = (result["origin"]["lat"], result["origin"]["lng"])
    destination = result["destination"]
    steps = result["route"]["steps"]

    # Arrival is near either the place coordinate or the route endpoint.
    # The route may end at the curb while the place coordinate is inside a building, differing by 20–30 meters.
    targets = [(destination["lat"], destination["lng"])]
    route_end = (steps[-1].get("end") or {}) if steps else {}
    if "latitude" in route_end and "longitude" in route_end:
        targets.append((route_end["latitude"], route_end["longitude"]))
    if min(haversine_m(origin, target) for target in targets) <= ARRIVE_M:
        return with_trip({"t": "nav", "status": "arrived", "name": short(destination["name"])}, trip)

    if not steps:
        return with_trip({"t": "nav", "status": "route_not_found"}, trip)

    # Navigator computes the current step and route distance to the next turn.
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
    # Google hints, such as "Take the stairs," are important for users with visual impairments.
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
    """Combine the additional Google guidance for a step into one sentence."""
    notes = [note.strip() for note in step.get("notes") or [] if note and note.strip()]
    return short("; ".join(notes)) if notes else None
