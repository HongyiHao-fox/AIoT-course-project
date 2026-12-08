"""Display navigation results shared by recording uploads and BLE."""


def print_navigation(result):
    asr = result.get("asr") or {}
    if asr.get("text"):
        print("识别文字", asr["text"])

    status = result.get("status")
    print("服务器状态", status)

    destination = result.get("destination")
    if destination:
        if destination.get("name"):
            print("目的地", destination["name"])
        address = (
            destination.get("address")
            or destination.get("formatted_address")
            or destination.get("formattedAddress")
        )
        if address:
            print("目的地地址", address)
        elif not destination.get("name"):
            print("目的地详情", destination)

    route = result.get("route")
    if not route:
        if status == "waiting_for_gps":
            print("等待 GPS 起点定位")
        elif status == "place_not_found":
            print("未找到目的地", result.get("query", ""))
        elif status == "route_not_found":
            print("未找到步行路线")
        else:
            print("服务器返回", result)
        return

    print("步行总距离", route["distance_m"], "米")
    duration = route.get("duration")
    if duration:
        if duration.endswith("s"):
            duration = duration[:-1] + " 秒"
        print("预计用时", duration)

    steps = route.get("steps") or []
    if not steps:
        print("服务器未返回分步指令")
    for number, step in enumerate(steps, 1):
        instruction = step.get("instruction") or step.get("maneuver") or "无文字指令"
        print("{}. {}（{} 米）".format(number, instruction, step["distance_m"]))
        for note in step.get("notes") or ():
            print("   ", note)
