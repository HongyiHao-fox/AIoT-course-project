import CoreGraphics
import Foundation

func thing(_ label: String, x: Double, width: Double = 0.16, height: Double = 0.3) -> Sighting {
    Sighting(label: label, box: CGRect(x: x - width / 2, y: 0.4, width: width, height: height))
}

func bike(_ x: Double) -> Sighting {
    thing("bicycle", x: x)
}

// Feed frames in time order with a 0.3-second processing delay; return (time, spoken text).
func feed(_ alerter: inout ObstacleAlerter, _ frames: [(Double, [Sighting])], delay: Double = 0.3) -> [(Double, String)] {
    var said: [(Double, String)] = []
    for (time, sightings) in frames {
        if let text = alerter.update(sightings, at: time, now: time + delay) { said.append((time, text)) }
    }
    return said
}

func describe(_ said: [(Double, String)]) -> String {
    said.isEmpty ? "(silent)" : said.map { String(format: "%.0f s %@", $0.0, $0.1) }.joined(separator: ", ")
}

func alerterTests() {
    section("Scenario 2: YOLO multi-frame alerts (about 1 frame/s, simulated boxes with timestamps)")
    let s = ObstacleAlerter.Settings()
    print("  Settings: in the center at least \(s.centerHits) times in the last \(s.confirmFrames) frames (span ≤ \(s.confirmSpan) s); "
          + "gone after \(s.leaveFrames) frames in a row and ≥ \(s.leaveTime) s outside \(Obstacle.leftEdge - s.leaveMargin)–\(Obstacle.rightEdge + s.leaveMargin); "
          + "cooldown per object \(s.cooldown) s, gap per class \(s.sameLabelGap) s; frames older than \(s.freshness) s are ignored; "
          + "candidates expire after \(s.candidateGap) s without frames, everything resets after \(s.sceneGap) s")

    var alerter = ObstacleAlerter()
    let enter: [(Double, [Sighting])] = [(0, [bike(0.85)]), (1, [bike(0.75)]), (2, [bike(0.62)]), (3, [bike(0.55)]), (4, [bike(0.5)])]
    var said = feed(&alerter, enter + (5...12).map { (Double($0), [bike(0.5)]) })
    print("  A bicycle enters the center from the right and stays: \(describe(said))")
    expectEqual(said.map(\.1), ["Bicycle ahead."], "entering the center and staying alerts only once")
    expectEqual(said.first?.0, 4, "alerts the second time it is in the center (2 of 3 frames)")

    alerter = ObstacleAlerter()
    said = feed(&alerter, [(0, []), (1, [bike(0.5)]), (2, []), (3, []), (4, []), (5, [thing("person", x: 0.5)]), (6, [])])
    print("  A one-frame false detection: \(describe(said))")
    expectEqual(said.count, 0, "a one-frame false detection is not announced")

    alerter = ObstacleAlerter()
    said = feed(&alerter, enter + [(12, [bike(0.5)]), (13, [bike(0.52)]), (14, [bike(0.5)])])
    print("  Video pauses 8 s while the ESP32 speaks, the same bicycle is still there afterwards: \(describe(said))")
    expectEqual(said.map(\.1), ["Bicycle ahead."], "the same object is not repeated after the video resumes")

    alerter = ObstacleAlerter()
    said = feed(&alerter, enter + [(5, [bike(0.7)]), (6, []), (7, [])] + (8...14).map { (Double($0), []) }
        + [(15, [bike(0.5)]), (16, [bike(0.5)]), (17, [bike(0.5)])])
    print("  Clearly leaves (1 frame on the right + 2 frames unseen), then comes back: \(describe(said))")
    expectEqual(said.map(\.0), [4, 16], "coming back after leaving can alert again")

    alerter = ObstacleAlerter()
    said = feed(&alerter, enter + [(5, [bike(0.7)]), (6, [bike(0.5)]), (7, [bike(0.5)])])
    print("  On the right for only 1 frame, then back: \(describe(said))")
    expectEqual(said.count, 1, "one frame does not count as leaving")

    alerter = ObstacleAlerter()
    said = feed(&alerter, enter + [0.38, 0.42, 0.37, 0.43, 0.36, 0.41, 0.39, 0.44].enumerated().map { (Double(5 + $0.offset), [bike($0.element)]) })
    print("  Jitters around the center edge (0.36–0.44): \(describe(said))")
    expectEqual(said.count, 1, "jitter at the edge stays silent")

    alerter = ObstacleAlerter()
    said = feed(&alerter, enter + [(5, []), (6, [bike(0.5)]), (7, []), (8, [bike(0.5)]), (9, [bike(0.5)])])
    print("  Short misses (unseen every other frame): \(describe(said))")
    expectEqual(said.count, 1, "short misses do not repeat the alert")

    alerter = ObstacleAlerter()
    let pair: [(Double, [Sighting])] = [(0, [bike(0.45), bike(0.58)]), (1, [bike(0.46), bike(0.57)]),
        (2, [bike(0.46), bike(0.7)]), (3, [bike(0.46)]), (4, [bike(0.46)])]
    let rest: [(Double, [Sighting])] = (5...9).map { (Double($0), [bike(0.46)]) } + [(10, [bike(0.46), bike(0.56)]), (11, [bike(0.46), bike(0.56)])]
    said = feed(&alerter, pair + rest)
    print("  Two bicycles in one frame, the right one leaves and returns, the left one stays: \(describe(said))")
    expectEqual(said.map(\.0), [1, 11], "the two are tracked separately: one alert when they arrive together, one more when the one that left returns")

    // (frame time, processing completion time, detections); completion time only moves forward.
    func timed(_ frames: [(Double, Double, [Sighting])]) -> [(Double, String)] {
        var alerter = ObstacleAlerter()
        return frames.compactMap { time, now, sightings in alerter.update(sightings, at: time, now: now).map { (time, $0) } }
    }
    said = timed([(0, 0.2, [bike(0.5)]), (1, 3.0, [bike(0.5)]), (3, 3.2, [bike(0.5)])])
    print("  The frame from 1 s is only processed at 3.0 s (2 s late): \(describe(said))")
    expectEqual(said.map(\.0), [3], "old frames do not count (otherwise it would alert at 1 s)")
    said = timed([(0, 0.2, [bike(0.5)]), (2, 2.2, []), (1, 2.3, [bike(0.5)]), (3, 3.2, [bike(0.5)])])
    print("  The frame from 1 s arrives after the frame from 2 s: \(describe(said))")
    expectEqual(said.map(\.0), [3], "out-of-order frames do not count (otherwise it would alert at 1 s)")

    alerter = ObstacleAlerter()
    said = feed(&alerter, [(0, [bike(0.5)]), (6, [bike(0.5)]), (7, [bike(0.5)])])
    print("  Seen once, then no frames for 6 s: \(describe(said))")
    expectEqual(said.map(\.0), [7], "after a long gap an unconfirmed candidate expires and must be confirmed again")

    alerter = ObstacleAlerter()
    said = feed(&alerter, [(0, [thing("person", x: 0.5)]), (1, [thing("person", x: 0.5)]),
        (2, [thing("car", x: 0.5, width: 0.4)]), (3, [thing("car", x: 0.5, width: 0.4)]),
        (4, [thing("dog", x: 0.5)]), (5, [thing("dog", x: 0.5)]),
        (6, [thing("bicycle", x: 0.5, width: 0.05, height: 0.1)]), (7, [thing("bicycle", x: 0.5, width: 0.05, height: 0.1)])])
    print("  Pedestrian, car, dog, and a very small bicycle: \(describe(said))")
    expectEqual(said.map(\.1), ["Pedestrian ahead.", "Car ahead."], "only pedestrians, bicycles and cars alert; very small boxes do not count")

    section("Scenario 2b: near objects on the left or right, advise moving to the other side")
    // 0.25 × 0.4 = 10% of the frame counts as near; the default 0.16 × 0.3 = 4.8% is below 5%, so no direction advice
    func near(_ label: String, _ x: Double) -> Sighting { thing(label, x: x, width: 0.25, height: 0.4) }

    alerter = ObstacleAlerter()
    said = feed(&alerter, (0...9).map { (Double($0), [near("person", 0.2)]) })
    print("  A near pedestrian stays on the left: \(describe(said))")
    expectEqual(said.map(\.1), ["Go right."], "person on the left: says \"Go right.\" once")
    expectEqual(said.first?.0, 1, "advises the second time it is on the left (2 of 3 frames)")

    alerter = ObstacleAlerter()
    said = feed(&alerter, (0...4).map { (Double($0), [near("car", 0.8)]) })
    print("  A near car on the right: \(describe(said))")
    expectEqual(said.map(\.1), ["Go left."], "car on the right: says \"Go left.\"")

    alerter = ObstacleAlerter()
    said = feed(&alerter, (0...4).map { (Double($0), [thing("person", x: 0.2)]) })
    print("  A small pedestrian box on the left (4.8%, probably far away): \(describe(said))")
    expectEqual(said.count, 0, "too far (box too small): no direction advice")

    alerter = ObstacleAlerter()
    said = feed(&alerter, (0...4).map { (Double($0), [near("dog", 0.2)]) })
    print("  A near dog on the left: \(describe(said))")
    expectEqual(said.count, 0, "direction advice only for pedestrians, bicycles and cars")

    alerter = ObstacleAlerter()
    said = feed(&alerter, (0...4).map { (Double($0), [near("person", 0.2), near("bicycle", 0.8)]) })
    print("  A person on the left and a bicycle on the right: \(describe(said))")
    expectEqual(said.count, 0, "both sides are busy: no direction advice")

    alerter = ObstacleAlerter()
    said = feed(&alerter, (0...4).map { (Double($0), [near("bicycle", 0.5), near("person", 0.2)]) })
    print("  A bicycle in the center and a person on the left: \(describe(said))")
    expectEqual(said.map(\.1), ["Bicycle ahead.", "Go right."], "the object ahead comes first, the direction on the next frame")
    expectEqual(said.map(\.0), [1, 2], "at most one sentence per frame")

    alerter = ObstacleAlerter()
    said = feed(&alerter, (0...3).map { (Double($0), [near("person", 0.2)]) } + (4...11).map { (Double($0), []) }
        + (12...14).map { (Double($0), [near("person", 0.2)]) })
    print("  The person on the left is gone for 8 s, then returns: \(describe(said))")
    expectEqual(said.map(\.0), [1, 13], "coming back after leaving can advise again")

    alerter = ObstacleAlerter()
    said = feed(&alerter, [(0, [near("person", 0.2)]), (1, [near("person", 0.2)]), (2, [near("person", 0.5)]),
        (3, [near("person", 0.2)]), (4, [near("person", 0.2)])])
    print("  The person on the left moves to the center for one frame, then back: \(describe(said))")
    expectEqual(said.map(\.1), ["Go right."], "one frame does not count as leaving, so no repeat")

    section("Scenario 2: alerts only while navigating (SpeechCenter)")
    let rig = VoiceRig(phone: false)
    let frames = [(0.0, bike(0.5)), (1.0, bike(0.5)), (2.0, bike(0.5))]
    for (time, sighting) in frames {
        rig.run(until: time + 0.3)
        check(rig.center.frame([sighting], capturedAt: time) == nil, "not navigating yet: no alert for the frame at \(time) s")
    }
    rig.center.handle(["t": "dest", "status": "ok", "name": "Butler Library", "trip": "T"])
    rig.center.handle(["t": "nav", "status": "ok", "trip": "T", "route": 1, "step": 0, "now": "Head north", "in_m": 80, "left_m": 80])
    rig.run(until: 10)
    var spoken: [String] = []
    for time in [10.0, 11.0, 12.0] {
        rig.run(until: time + 0.3)
        if let text = rig.center.frame([bike(0.5)], capturedAt: time) { spoken.append(text) }
    }
    rig.run(until: 20)
    expectEqual(spoken, ["Bicycle ahead."], "one alert while navigating")
    let visualID = rig.link.clipsStarted.first { $0.text == "Bicycle ahead." }?.id
    expectEqual(visualID.map { $0 >> 14 }, 1, "the clip id kind of a visual alert is 1")
    rig.center.handle(["t": "nav", "status": "arrived", "name": "Butler Library", "trip": "T"])
    rig.run(until: 30)
    check(rig.center.frame([bike(0.5)], capturedAt: 30) == nil && rig.center.frame([bike(0.5)], capturedAt: 31) == nil,
          "no more alerts after arrival")
    check(rig.center.alerter.trackCount == 0, "tracking is cleared on arrival")
}
