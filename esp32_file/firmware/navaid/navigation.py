"""Display navigation results shared by recording uploads and BLE."""


def print_navigation(result):
    asr = result.get("asr") or {}
    if asr.get("text"):
        print("Recognized text", asr["text"])

    status = result.get("status")
    print("Status", status)

    destination = result.get("destination")
    if destination:
        if destination.get("name"):
            print("Destination", destination["name"])
        address = (
            destination.get("address")
            or destination.get("formatted_address")
            or destination.get("formattedAddress")
        )
        if address:
            print("Destination address", address)
        elif not destination.get("name"):
            print("Destination details", destination)

    route = result.get("route")
    if not route:
        if status == "waiting_for_gps":
            print("Waiting for a GPS position")
        elif status == "place_not_found":
            print("Destination not found", result.get("query", ""))
        elif status == "route_not_found":
            print("No walking route found")
        else:
            print("Result", result)
        return

    print("Total walking distance", route["distance_m"], "m")
    duration = route.get("duration")
    if duration:
        if duration.endswith("s"):
            duration = duration[:-1] + " s"
        print("Estimated time", duration)

    steps = route.get("steps") or []
    if not steps:
        print("No step-by-step instructions")
    for number, step in enumerate(steps, 1):
        instruction = step.get("instruction") or step.get("maneuver") or "no instruction text"
        print("{}. {} ({} m)".format(number, instruction, step["distance_m"]))
        for note in step.get("notes") or ():
            print("   ", note)
