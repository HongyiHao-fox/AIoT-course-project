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
    section("Scenario 3: a visual alert and a turn at the same time → the turn comes first; an emergency then interrupts, and the expired visual alert is not replayed")
    let rig = VoiceRig()
    startTrip(rig)
    rig.run(until: 19)
    _ = frameAt(rig, 19.0, [bike(0.5)])
    let alert = frameAt(rig, 20.0, [bike(0.5)])
    expectEqual(alert, "Bicycle ahead.", "20 s: bicycle confirmed (first)")
    let turn = rig.center.handle(navMessage("T1", step: 1, now: "Turn left onto Broadway", inM: 120, left: 180))
    expectEqual(turn, ["Turn left onto Broadway."], "20 s: enters the turn step at the same time (second)")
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
    check(turnIndex != nil && bikeIndex != nil && turnIndex! < bikeIndex!, "sent to the ESP32: the turn first, then the bicycle (\(sent))")
    expectEqual(rig.phoneStopped.first?.text, "Bicycle ahead.", "iPhone: the visual alert being spoken makes way for the turn")
    let phoneAfter20 = rig.phoneSaid.filter { $0.time >= 20 }.map(\.text)
    expectEqual(Array(phoneAfter20.prefix(3)), ["Bicycle ahead.", "Turn left onto Broadway.", "Bicycle ahead."],
                "iPhone: visual alert interrupted → turn → visual alert that is still valid")
    check(rig.phoneStopped.contains { $0.text == "Bicycle ahead." && $0.time >= 22.5 }, "iPhone: the visual alert stops during an emergency")
    check(!rig.phoneSaid.contains { $0.time > 22.5 && $0.text == "Bicycle ahead." }, "iPhone: the visual alert is not replayed after the emergency")

    let bikeID = rig.link.clipsStarted.first { $0.text == "Bicycle ahead." }?.id
    check(bikeID.map { !rig.link.fullySent($0) } == true, "the bicycle alert expires at 22.8 s before it is fully sent: the last packet is not sent, so the ESP32 does not play it")

    section("Scenario 3 (continued): a turn arrives while a visual alert is being sent → sending stops, the ESP32 drops the cut clip and plays the turn normally; the car alert is still valid and comes after the turn")
    _ = frameAt(rig, 39.0, [thing("car", x: 0.5, width: 0.4)])
    let car = frameAt(rig, 40.0, [thing("car", x: 0.5, width: 0.4)])
    expectEqual(car, "Car ahead.", "40 s: car confirmed (frame complete at 39.8 s, expires at 42.8 s)")
    rig.run(until: 40.5)
    _ = rig.center.handle(navMessage("T1", step: 2, now: "Turn right", inM: 90, left: 90))
    rig.run(until: 43.0)
    _ = rig.center.handle(navMessage("T1", step: 2, now: "Turn right", inM: 80, left: 80))
    rig.run(until: 60)
    let cut = rig.link.commands.first { $0["t"] as? String == "speech_cancel" && $0["sent"] != nil }
    let cutBytes = cut?["sent"] as? Int ?? 0
    check(cutBytes > SpeakerStream.headerBytes, "stops sending the car alert: tells the ESP32 only \(cutBytes) bytes were sent")
    let afterTurn = rig.sentTexts.drop { $0 != "Turn right." }
    expectEqual(Array(afterTurn.prefix(2)), ["Turn right.", "Car ahead."], "the car alert is still valid and is sent again after the turn")
    let carID = rig.link.clipsStarted.last { $0.text == "Car ahead." }?.id ?? 0
    check(rig.link.fullySent(carID), "the resent car alert is fully sent before 42.8 s")
    check(!rig.link.commands.contains { ($0["ids"] as? [Int])?.contains(Int(carID)) == true },
          "at the 43 s GPS update the car alert is already on the ESP32: reaching its time limit does not cancel it (it finishes playing)")
    rig.link.writeTrace("priority_emergency", expect: [
        "heard": [
            "Route to Butler Library: 300 meters, about 4 minutes.", "Head north on Broadway.",
            "Turn left onto Broadway. (cut)", "EMERGENCY", "Turn left onto Broadway.",
            "Turn right.", "Car ahead.",
        ],
        "never": ["Bicycle ahead."],
    ], to: traces)

    section("A visual alert expires before it is fully sent: sending stops before the last packet, so the ESP32 never gets a full clip and never plays half a sentence")
    let late = VoiceRig(phone: false)
    late.renderDelay = 1.0
    startTrip(late)
    late.run(until: 30)
    _ = late.center.frame([thing("person", x: 0.5)], capturedAt: 28.6)
    late.run(until: 31)
    let person = late.center.frame([thing("person", x: 0.5)], capturedAt: 29.6)
    expectEqual(person, "Pedestrian ahead.", "31 s: pedestrian confirmed (frame complete at 29.6 s, processed 1.4 s late, expires at 32.6 s)")
    late.run(until: 40)
    let personID = late.link.clipsStarted.first { $0.text == "Pedestrian ahead." }?.id ?? 0
    check(!late.link.fullySent(personID), "synthesis took 1 s and sending is not finished at 32.6 s: the last packet is not sent")
    check(late.link.commands.contains { $0["id"] as? Int == Int(personID) && $0["sent"] != nil }, "tells the ESP32 where the clip was cut")
    check(late.logs.contains { $0.contains("Stopped sending expired speech: Pedestrian ahead.") }, "the log records that sending stopped")
    late.link.writeTrace("late_visual", expect: [
        "heard": ["Route to Butler Library: 300 meters, about 4 minutes.", "Head north on Broadway."],
        "never": ["Pedestrian ahead."],
    ], to: traces)

    section("iPhone: a visual alert that expires after it starts is not cut off by a GPS update")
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
    expectEqual(tailSaid.map(\.text), ["Turn left onto Broadway.", "Pedestrian ahead."], "the pedestrian alert follows the turn (starts at 31.68 s, expires at 32.0 s)")
    check(!tail.phoneStopped.contains { $0.text == "Pedestrian ahead." }, "GPS update at 32.3 s: the pedestrian alert that already started is finished")

    section("Scenario 4: BLE disconnects in the middle of a sentence and reconnects; the destination changes on the way")
    let net = VoiceRig()
    startTrip(net)
    // The ESP32 playback times for the first two sentences come from firmware replay (esp32_file/tests/test_traces.py).
    net.run(until: 7.85)
    let firstTwo = net.link.clipsStarted.prefix(2).map(\.id)
    expectEqual(firstTwo.count, 2, "the overview and the first step were both sent")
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
    expectEqual(net.sentTexts.filter { $0 == "Turn left onto Broadway." }.count, 2, "the turn that was cut by the disconnect is sent again after reconnecting")
    expectEqual(net.sentTexts.filter { $0.hasPrefix("Route to Butler Library") }.count, 1, "the overview that the ESP32 reported as played is not sent again")

    _ = net.center.handle(navMessage("T1", step: 2, now: "Turn right onto W 116th St", inM: 15, left: 140,
                                       next: "Turn left onto Amsterdam Ave", note: "Take the stairs"))
    net.run(until: 44.5)
    let newTrip = net.center.handle(["t": "dest", "status": "ok", "name": "Low Library", "trip": "T2"])
        + net.center.handle(navMessage("T2", step: 0, now: "Head east on W 116th St", inM: 90, left: 180))
    expectEqual(newTrip, ["Route to Low Library: 180 meters, about 2 minutes.", "Head east on W 116th St."], "44.5 s: new destination")
    net.run(until: 70)
    let cancels = net.link.commands.filter { $0["t"] as? String == "speech_cancel" }
    check(cancels.contains { $0["ids"] != nil }, "old route speech already on the ESP32 is cancelled: \(cancels)")
    check(cancels.contains { $0["sent"] != nil }, "old route speech being sent is stopped")
    let afterChange = net.link.clipsStarted.map(\.text).drop { $0 != "Route to Low Library: 180 meters, about 2 minutes." }
    expectEqual(Array(afterChange), ["Route to Low Library: 180 meters, about 2 minutes.", "Head east on W 116th St."],
                "only speech for the new route is sent after the destination changes")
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

    section("iPhone playback: pauses during an emergency, then repeats only route speech that is still valid")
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
    expectEqual(phoneTexts, ["Turn left onto Broadway.", "Turn left onto Broadway."], "the emergency interrupts the turn, which is repeated afterwards; the visual alert is not")

    section("Expired speech: dropped if it becomes invalid during synthesis or in the queue")
    let stale = VoiceRig(phone: false)
    stale.renderDelay = 1.0
    startTrip(stale)
    stale.run(until: 0.5)
    _ = stale.center.handle(["t": "dest", "status": "ok", "name": "Low Library", "trip": "T2"])
    stale.run(until: 10)
    expectEqual(stale.sentTexts, [], "the destination changed while the old overview was being synthesized: nothing from it is sent")
    check(stale.logs.contains { $0.contains("Dropped expired speech") }, "the log records the drop")

    section("Old firmware (no hello v2 reply): never stops a clip midway, sends no cancel, new speech is sent as usual")
    let old = VoiceRig(phone: false)
    old.link.version = 1
    startTrip(old)
    old.run(until: 1.0)
    _ = old.center.handle(["t": "dest", "status": "ok", "name": "Low Library", "trip": "T2"])
    _ = old.center.handle(navMessage("T2", step: 0, now: "Head east on W 116th St", inM: 90, left: 180))
    old.run(until: 30)
    let oldCommands = old.link.commands.filter { $0["t"] as? String == "speech_cancel" }
    expectEqual(oldCommands.count, 0, "no speech_cancel for old firmware")
    expectEqual(old.sentTexts, ["Route to Butler Library: 300 meters, about 4 minutes.",
                                "Route to Low Library: 180 meters, about 2 minutes.", "Head east on W 116th St."],
                "the old sentence being sent is finished, queued old sentences are dropped, new ones are sent as usual")
    old.link.writeTrace("old_firmware", expect: [
        "firmware_version": 1,
        "heard": ["Route to Butler Library: 300 meters, about 4 minutes.",
                  "Route to Low Library: 180 meters, about 2 minutes.", "Head east on W 116th St."],
    ], to: traces)
}
