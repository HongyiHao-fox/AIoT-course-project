import Foundation

func navMessage(
    _ trip: String, route: Int = 1, step: Int, now: String, inM: Int, left: Int = 200,
    next: String = "Turn left onto Amsterdam Ave", maneuver: String = "TURN_LEFT", note: String? = nil
) -> [String: Any] {
    var message: [String: Any] = [
        "t": "nav", "status": "ok", "trip": trip, "route": route, "step": step, "now": now,
        "in_m": inM, "left_m": left, "maneuver": maneuver, "next": next,
    ]
    if let note { message["note"] = note }
    return message
}

func startTrip(_ rig: VoiceRig, trip: String = "T1", name: String = "Butler Library") {
    rig.center.handle(["t": "dest", "status": "ok", "name": name, "trip": trip])
    rig.center.handle(navMessage(trip, step: 0, now: "Head north on Broadway", inM: 150, left: 300))
}

// Process a frame at time seconds; the frame was received 0.2 seconds earlier.
func frameAt(_ rig: VoiceRig, _ time: Double, _ sightings: [Sighting]) -> String? {
    rig.run(until: time)
    return rig.center.frame(sightings, capturedAt: time - 0.2)
}

func speechTests(traces: URL?) {
    section("场景 3：视觉提醒和转弯同时触发 → 先转弯；随后紧急告警打断，解除后不补过期的视觉提醒")
    let rig = VoiceRig()
    startTrip(rig)
    rig.run(until: 19)
    _ = frameAt(rig, 19.0, [bike(0.5)])
    let alert = frameAt(rig, 20.0, [bike(0.5)])
    expectEqual(alert, "Bicycle ahead.", "20 秒：自行车确认（先到）")
    let turn = rig.center.handle(navMessage("T1", step: 1, now: "Turn left onto Broadway", inM: 120, left: 180))
    expectEqual(turn, ["Turn left onto Broadway."], "20 秒：同时进入转弯步骤（后到）")
    rig.run(until: 22.5)
    rig.link.boardEvent(at: 22.5, ["op": "emergency", "on": true])
    rig.run(until: 22.55)
    rig.center.board(["t": "emergency", "on": true])
    rig.run(until: 26.5)
    rig.link.boardEvent(at: 26.5, ["op": "emergency", "on": false])
    rig.run(until: 26.55)
    rig.center.board(["t": "emergency", "on": false])

    let sent = rig.sentTexts
    let turnIndex = sent.firstIndex(of: "Turn left onto Broadway.")
    let bikeIndex = sent.firstIndex(of: "Bicycle ahead.")
    check(turnIndex != nil && bikeIndex != nil && turnIndex! < bikeIndex!, "发给 ESP32：转弯在前，自行车在后（\(sent)）")
    expectEqual(rig.phoneStopped.first?.text, "Bicycle ahead.", "iPhone：正在说的视觉提醒给转弯让路")
    let phoneAfter20 = rig.phoneSaid.filter { $0.time >= 20 }.map(\.text)
    expectEqual(Array(phoneAfter20.prefix(3)), ["Bicycle ahead.", "Turn left onto Broadway.", "Bicycle ahead."],
                "iPhone：视觉提醒被打断 → 转弯 → 还有效的视觉提醒")
    check(rig.phoneStopped.contains { $0.text == "Bicycle ahead." && $0.time >= 22.5 }, "iPhone：紧急告警时停下视觉提醒")
    check(!rig.phoneSaid.contains { $0.time > 22.5 && $0.text == "Bicycle ahead." }, "iPhone：告警解除后不补视觉提醒")

    let bikeID = rig.link.clipsStarted.first { $0.text == "Bicycle ahead." }?.id
    check(bikeID.map { !rig.link.fullySent($0) } == true, "自行车提醒 22.8 秒过期时还没发完：最后一包没发，ESP32 不会播")

    section("场景 3（续）：视觉提醒正在发送时来了转弯 → 停发半句，ESP32 按截断位置丢掉，转弯照常解析播放；汽车提醒还没过期，转弯之后说")
    _ = frameAt(rig, 39.0, [thing("car", x: 0.5, width: 0.4)])
    let car = frameAt(rig, 40.0, [thing("car", x: 0.5, width: 0.4)])
    expectEqual(car, "Car ahead.", "40 秒：汽车确认（画面 39.8 秒收齐，42.8 秒过期）")
    rig.run(until: 40.5)
    _ = rig.center.handle(navMessage("T1", step: 2, now: "Turn right", inM: 90, left: 90))
    rig.run(until: 43.0)
    _ = rig.center.handle(navMessage("T1", step: 2, now: "Turn right", inM: 80, left: 80))
    rig.run(until: 60)
    let cut = rig.link.commands.first { $0["t"] as? String == "speech_cancel" && $0["sent"] != nil }
    let cutBytes = cut?["sent"] as? Int ?? 0
    check(cutBytes > SpeakerStream.headerBytes, "停发汽车提醒：告诉 ESP32 只发了 \(cutBytes) 字节")
    let afterTurn = rig.sentTexts.drop { $0 != "Turn right." }
    expectEqual(Array(afterTurn.prefix(2)), ["Turn right.", "Car ahead."], "转弯发完后，还有效的汽车提醒重新发送")
    let carID = rig.link.clipsStarted.last { $0.text == "Car ahead." }?.id ?? 0
    check(rig.link.fullySent(carID), "重新发送的汽车提醒在 42.8 秒前发完")
    check(!rig.link.commands.contains { ($0["ids"] as? [Int])?.contains(Int(carID)) == true },
          "43 秒 GPS 更新时汽车提醒已经在 ESP32 上：只是到了时间，不取消（开始播的要播完）")
    rig.link.writeTrace("priority_emergency", expect: [
        "heard": [
            "Route to Butler Library: 300 meters, about 4 minutes.", "Head north on Broadway.",
            "Turn left onto Broadway. (cut)", "EMERGENCY", "Turn left onto Broadway.",
            "Turn right.", "Car ahead.",
        ],
        "never": ["Bicycle ahead."],
    ], to: traces)

    section("视觉提醒发完之前就过期：最后一包之前停发，ESP32 收不到完整的一句，不会只播半句")
    let late = VoiceRig(phone: false)
    late.renderDelay = 1.0
    startTrip(late)
    late.run(until: 30)
    _ = late.center.frame([thing("person", x: 0.5)], capturedAt: 28.6)
    late.run(until: 31)
    let person = late.center.frame([thing("person", x: 0.5)], capturedAt: 29.6)
    expectEqual(person, "Pedestrian ahead.", "31 秒：行人确认（画面 29.6 秒收齐、处理晚了 1.4 秒，32.6 秒过期）")
    late.run(until: 40)
    let personID = late.link.clipsStarted.first { $0.text == "Pedestrian ahead." }?.id ?? 0
    check(!late.link.fullySent(personID), "合成用了 1 秒，32.6 秒时还在发：最后一包没发")
    check(late.link.commands.contains { $0["id"] as? Int == Int(personID) && $0["sent"] != nil }, "告诉 ESP32 在哪里截断")
    check(late.logs.contains { $0.contains("Stopped sending expired speech: Pedestrian ahead.") }, "日志里记下停发")
    late.link.writeTrace("late_visual", expect: [
        "heard": ["Route to Butler Library: 300 meters, about 4 minutes.", "Head north on Broadway."],
        "never": ["Pedestrian ahead."],
    ], to: traces)

    section("iPhone：视觉提醒开口以后才到期，GPS 更新不会把它掐断")
    let tail = VoiceRig()
    startTrip(tail)
    tail.run(until: 30)
    _ = tail.center.handle(navMessage("T1", step: 1, now: "Turn left onto Broadway", inM: 120, left: 180))
    _ = tail.center.frame([thing("person", x: 0.5)], capturedAt: 28.6)
    tail.run(until: 30.5)
    _ = tail.center.frame([thing("person", x: 0.5)], capturedAt: 29.0)
    tail.run(until: 32.3)
    _ = tail.center.handle(navMessage("T1", step: 1, now: "Turn left onto Broadway", inM: 100, left: 160))
    tail.run(until: 40)
    let tailSaid = tail.phoneSaid.filter { $0.time >= 30 }
    expectEqual(tailSaid.map(\.text), ["Turn left onto Broadway.", "Pedestrian ahead."], "转弯说完再说行人（31.68 秒开口，32.0 秒到期）")
    check(!tail.phoneStopped.contains { $0.text == "Pedestrian ahead." }, "32.3 秒 GPS 更新：已经开口的行人提醒说完")

    section("场景 4：BLE 在半句时断开再重连；中途换目的地")
    let net = VoiceRig()
    startTrip(net)
    // The ESP32 playback times for the first two sentences come from firmware replay (esp32_file/tests/test_traces.py).
    net.run(until: 7.85)
    let firstTwo = net.link.clipsStarted.prefix(2).map(\.id)
    expectEqual(firstTwo.count, 2, "概况和第一步都发出去了")
    for (time, id) in zip([7.85, 9.65], firstTwo) {
        net.run(until: time)
        net.center.board(["t": "speech", "id": Int(id), "state": "done"])
    }
    net.run(until: 20)
    _ = net.center.handle(navMessage("T1", step: 1, now: "Turn left onto Broadway", inM: 120, left: 180))
    net.run(until: 21.0)
    net.disconnect()
    net.run(until: 23.0)
    net.reconnect()
    net.run(until: 40)
    expectEqual(net.sentTexts.filter { $0 == "Turn left onto Broadway." }.count, 2, "断线时没发完的转弯重连后重发")
    expectEqual(net.sentTexts.filter { $0.hasPrefix("Route to Butler Library") }.count, 1, "ESP32 报告播完的概况不重发")

    _ = net.center.handle(navMessage("T1", step: 2, now: "Turn right onto W 116th St", inM: 15, left: 140,
                                       next: "Turn left onto Amsterdam Ave", note: "Take the stairs"))
    net.run(until: 44.5)
    let newTrip = net.center.handle(["t": "dest", "status": "ok", "name": "Low Library", "trip": "T2"])
        + net.center.handle(navMessage("T2", step: 0, now: "Head east on W 116th St", inM: 90, left: 180))
    expectEqual(newTrip, ["Route to Low Library: 180 meters, about 2 minutes.", "Head east on W 116th St."], "44.5 秒：换目的地")
    net.run(until: 70)
    let cancels = net.link.commands.filter { $0["t"] as? String == "speech_cancel" }
    check(cancels.contains { $0["ids"] != nil }, "已经在 ESP32 上的旧路线语音被取消：\(cancels)")
    check(cancels.contains { $0["sent"] != nil }, "正在发送的旧路线语音被停发")
    let afterChange = net.link.clipsStarted.map(\.text).drop { $0 != "Route to Low Library: 180 meters, about 2 minutes." }
    expectEqual(Array(afterChange), ["Route to Low Library: 180 meters, about 2 minutes.", "Head east on W 116th St."],
                "换目的地以后只发新路线的语音")
    net.link.writeTrace("disconnect_destination", expect: [
        "heard": [
            "Route to Butler Library: 300 meters, about 4 minutes.", "Head north on Broadway.",
            "Turn left onto Broadway.",
            "Turn right onto W 116th St. Take the stairs. (cut)",
            "Route to Low Library: 180 meters, about 2 minutes.", "Head east on W 116th St.",
        ],
        "never": ["In 15 meters, turn left onto Amsterdam Ave."],
        "quiet_after": ["t": 44.5, "texts": ["Turn right onto W 116th St. Take the stairs.", "In 15 meters, turn left onto Amsterdam Ave."]],
    ], to: traces)

    section("iPhone 播放：紧急告警暂停，解除后只重说仍然有效的路线语音")
    let phone = VoiceRig()
    startTrip(phone)
    phone.run(until: 30)
    _ = phone.center.handle(navMessage("T1", step: 1, now: "Turn left onto Broadway", inM: 120, left: 180))
    phone.run(until: 30.5)
    _ = frameAt(phone, 30.6, [bike(0.5)])
    _ = frameAt(phone, 31.0, [bike(0.5)])
    phone.center.board(["t": "emergency", "on": true])
    phone.run(until: 35)
    phone.center.board(["t": "emergency", "on": false])
    phone.run(until: 45)
    let phoneTexts = phone.phoneSaid.filter { $0.time >= 30 }.map(\.text)
    expectEqual(phoneTexts, ["Turn left onto Broadway.", "Turn left onto Broadway."], "告警打断转弯，解除后重说；视觉提醒不补")

    section("过期的语音：在合成、排队时作废就丢掉")
    let stale = VoiceRig(phone: false)
    stale.renderDelay = 1.0
    startTrip(stale)
    stale.run(until: 0.5)
    _ = stale.center.handle(["t": "dest", "status": "ok", "name": "Low Library", "trip": "T2"])
    stale.run(until: 10)
    expectEqual(stale.sentTexts, [], "旧行程的概况还在合成时就换了目的地：一句也不发")
    check(stale.logs.contains { $0.contains("Dropped expired speech") }, "日志里记下丢弃")

    section("兼容旧固件（没有回 hello v2）：不中途停发、不发取消，新语音照常发")
    let old = VoiceRig(phone: false)
    old.link.version = 1
    startTrip(old)
    old.run(until: 1.0)
    _ = old.center.handle(["t": "dest", "status": "ok", "name": "Low Library", "trip": "T2"])
    _ = old.center.handle(navMessage("T2", step: 0, now: "Head east on W 116th St", inM: 90, left: 180))
    old.run(until: 30)
    let oldCommands = old.link.commands.filter { $0["t"] as? String == "speech_cancel" }
    expectEqual(oldCommands.count, 0, "旧固件不发 speech_cancel")
    expectEqual(old.sentTexts, ["Route to Butler Library: 300 meters, about 4 minutes.",
                                "Route to Low Library: 180 meters, about 2 minutes.", "Head east on W 116th St."],
                "正在发的旧句子发完，排队的旧句子丢掉，新句子照常发")
    old.link.writeTrace("old_firmware", expect: [
        "firmware_version": 1,
        "heard": ["Route to Butler Library: 300 meters, about 4 minutes.",
                  "Route to Low Library: 180 meters, about 2 minutes.", "Head east on W 116th St."],
    ], to: traces)
}
