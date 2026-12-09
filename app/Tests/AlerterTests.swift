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
    said.isEmpty ? "（安静）" : said.map { String(format: "%.0f s %@", $0.0, $0.1) }.joined(separator: "，")
}

func alerterTests() {
    section("场景 2：YOLO 多帧提醒（约 1 帧/秒，带时间戳的模拟检测框）")
    let s = ObstacleAlerter.Settings()
    print("  参数：最近 \(s.confirmFrames) 帧至少 \(s.centerHits) 次在中间（跨度 ≤ \(s.confirmSpan) 秒）；"
          + "离开要连续 \(s.leaveFrames) 帧且 ≥ \(s.leaveTime) 秒在 \(Obstacle.leftEdge - s.leaveMargin)–\(Obstacle.rightEdge + s.leaveMargin) 之外；"
          + "同一目标冷却 \(s.cooldown) 秒，同类间隔 \(s.sameLabelGap) 秒；画面超过 \(s.freshness) 秒不用；"
          + "断帧 \(s.candidateGap) 秒候选作废，\(s.sceneGap) 秒全部重来")

    var alerter = ObstacleAlerter()
    let enter: [(Double, [Sighting])] = [(0, [bike(0.85)]), (1, [bike(0.75)]), (2, [bike(0.62)]), (3, [bike(0.55)]), (4, [bike(0.5)])]
    var said = feed(&alerter, enter + (5...12).map { (Double($0), [bike(0.5)]) })
    print("  自行车从右侧进入中央并停留：\(describe(said))")
    expectEqual(said.map(\.1), ["Bicycle ahead."], "进入中央并停留只提醒一次")
    expectEqual(said.first?.0, 4, "第二次在中间（2/3 帧）时提醒")

    alerter = ObstacleAlerter()
    said = feed(&alerter, [(0, []), (1, [bike(0.5)]), (2, []), (3, []), (4, []), (5, [thing("person", x: 0.5)]), (6, [])])
    print("  单帧误检：\(describe(said))")
    expectEqual(said.count, 0, "单帧误检不播报")

    alerter = ObstacleAlerter()
    said = feed(&alerter, enter + [(12, [bike(0.5)]), (13, [bike(0.52)]), (14, [bike(0.5)])])
    print("  提醒后 ESP32 播语音、视频停了 8 秒，恢复后同一辆车还在：\(describe(said))")
    expectEqual(said.map(\.1), ["Bicycle ahead."], "视频暂停恢复后同一目标不重播")

    alerter = ObstacleAlerter()
    said = feed(&alerter, enter + [(5, [bike(0.7)]), (6, []), (7, [])] + (8...14).map { (Double($0), []) }
        + [(15, [bike(0.5)]), (16, [bike(0.5)]), (17, [bike(0.5)])])
    print("  明确离开（右侧 1 帧 + 2 帧看不到）后重新进入：\(describe(said))")
    expectEqual(said.map(\.0), [4, 16], "离场后重新进入可以再次提醒")

    alerter = ObstacleAlerter()
    said = feed(&alerter, enter + [(5, [bike(0.7)]), (6, [bike(0.5)]), (7, [bike(0.5)])])
    print("  只在右边出现 1 帧又回来：\(describe(said))")
    expectEqual(said.count, 1, "一帧不算离开")

    alerter = ObstacleAlerter()
    said = feed(&alerter, enter + [0.38, 0.42, 0.37, 0.43, 0.36, 0.41, 0.39, 0.44].enumerated().map { (Double(5 + $0.offset), [bike($0.element)]) })
    print("  在中央边界（0.36–0.44）来回抖：\(describe(said))")
    expectEqual(said.count, 1, "边界抖动保持安静")

    alerter = ObstacleAlerter()
    said = feed(&alerter, enter + [(5, []), (6, [bike(0.5)]), (7, []), (8, [bike(0.5)]), (9, [bike(0.5)])])
    print("  短暂漏检（隔一帧看不到）：\(describe(said))")
    expectEqual(said.count, 1, "短暂漏检不重播")

    alerter = ObstacleAlerter()
    let pair: [(Double, [Sighting])] = [(0, [bike(0.45), bike(0.58)]), (1, [bike(0.46), bike(0.57)]),
        (2, [bike(0.46), bike(0.7)]), (3, [bike(0.46)]), (4, [bike(0.46)])]
    let rest: [(Double, [Sighting])] = (5...9).map { (Double($0), [bike(0.46)]) } + [(10, [bike(0.46), bike(0.56)]), (11, [bike(0.46), bike(0.56)])]
    said = feed(&alerter, pair + rest)
    print("  同一帧两辆自行车，右边那辆离开后又回来，左边那辆一直在：\(describe(said))")
    expectEqual(said.map(\.0), [1, 11], "两辆车分开跟踪：一起进来说一次，离开的那辆回来再说一次")

    // (frame time, processing completion time, detections); completion time only moves forward.
    func timed(_ frames: [(Double, Double, [Sighting])]) -> [(Double, String)] {
        var alerter = ObstacleAlerter()
        return frames.compactMap { time, now, sightings in alerter.update(sightings, at: time, now: now).map { (time, $0) } }
    }
    said = timed([(0, 0.2, [bike(0.5)]), (1, 3.0, [bike(0.5)]), (3, 3.2, [bike(0.5)])])
    print("  1 秒的画面 3.0 秒才处理完（晚了 2 秒）：\(describe(said))")
    expectEqual(said.map(\.0), [3], "过旧的画面不算数（算了就会在 1 秒提醒）")
    said = timed([(0, 0.2, [bike(0.5)]), (2, 2.2, []), (1, 2.3, [bike(0.5)]), (3, 3.2, [bike(0.5)])])
    print("  1 秒的画面在 2 秒的画面之后才到：\(describe(said))")
    expectEqual(said.map(\.0), [3], "乱序的画面不算数（算了就会在 1 秒提醒）")

    alerter = ObstacleAlerter()
    said = feed(&alerter, [(0, [bike(0.5)]), (6, [bike(0.5)]), (7, [bike(0.5)])])
    print("  看到 1 次后断帧 6 秒：\(describe(said))")
    expectEqual(said.map(\.0), [7], "长时间没有新画面，未确认的候选作废，要重新确认")

    alerter = ObstacleAlerter()
    said = feed(&alerter, [(0, [thing("person", x: 0.5)]), (1, [thing("person", x: 0.5)]),
        (2, [thing("car", x: 0.5, width: 0.4)]), (3, [thing("car", x: 0.5, width: 0.4)]),
        (4, [thing("dog", x: 0.5)]), (5, [thing("dog", x: 0.5)]),
        (6, [thing("bicycle", x: 0.5, width: 0.05, height: 0.1)]), (7, [thing("bicycle", x: 0.5, width: 0.05, height: 0.1)])])
    print("  行人、汽车、狗、很小的自行车：\(describe(said))")
    expectEqual(said.map(\.1), ["Pedestrian ahead.", "Car ahead."], "只提醒行人、自行车、汽车；太小的框不算")

    section("场景 2b：左右两边很近的目标，提醒往另一边走")
    // 0.25 × 0.4 = 10% 的画面，算近；默认的 0.16 × 0.3 = 4.8%，不到 5%，不给方向建议
    func near(_ label: String, _ x: Double) -> Sighting { thing(label, x: x, width: 0.25, height: 0.4) }

    alerter = ObstacleAlerter()
    said = feed(&alerter, (0...9).map { (Double($0), [near("person", 0.2)]) })
    print("  很近的行人一直在左边：\(describe(said))")
    expectEqual(said.map(\.1), ["Go right."], "左边有人：说一次 Go right.")
    expectEqual(said.first?.0, 1, "第二次在左边（2/3 帧）时提醒")

    alerter = ObstacleAlerter()
    said = feed(&alerter, (0...4).map { (Double($0), [near("car", 0.8)]) })
    print("  很近的汽车在右边：\(describe(said))")
    expectEqual(said.map(\.1), ["Go left."], "右边有车：说 Go left.")

    alerter = ObstacleAlerter()
    said = feed(&alerter, (0...4).map { (Double($0), [thing("person", x: 0.2)]) })
    print("  左边的行人框很小（4.8%，可能在远处）：\(describe(said))")
    expectEqual(said.count, 0, "太远（框太小）不给方向建议")

    alerter = ObstacleAlerter()
    said = feed(&alerter, (0...4).map { (Double($0), [near("dog", 0.2)]) })
    print("  左边很近的狗：\(describe(said))")
    expectEqual(said.count, 0, "只对行人、自行车、汽车给方向建议")

    alerter = ObstacleAlerter()
    said = feed(&alerter, (0...4).map { (Double($0), [near("person", 0.2), near("bicycle", 0.8)]) })
    print("  左边有人，右边有自行车：\(describe(said))")
    expectEqual(said.count, 0, "两边都有东西：不指挥往哪边走")

    alerter = ObstacleAlerter()
    said = feed(&alerter, (0...4).map { (Double($0), [near("bicycle", 0.5), near("person", 0.2)]) })
    print("  中间有自行车，左边有人：\(describe(said))")
    expectEqual(said.map(\.1), ["Bicycle ahead.", "Go right."], "先说前方的，下一帧再说方向")
    expectEqual(said.map(\.0), [1, 2], "一帧最多说一句")

    alerter = ObstacleAlerter()
    said = feed(&alerter, (0...3).map { (Double($0), [near("person", 0.2)]) } + (4...11).map { (Double($0), []) }
        + (12...14).map { (Double($0), [near("person", 0.2)]) })
    print("  左边的人离开 8 秒后又出现：\(describe(said))")
    expectEqual(said.map(\.0), [1, 13], "离开后重新出现可以再提醒")

    alerter = ObstacleAlerter()
    said = feed(&alerter, [(0, [near("person", 0.2)]), (1, [near("person", 0.2)]), (2, [near("person", 0.5)]),
        (3, [near("person", 0.2)]), (4, [near("person", 0.2)])])
    print("  左边的人往中间晃了一帧又回去：\(describe(said))")
    expectEqual(said.map(\.1), ["Go right."], "一帧不算离开，不重复说")

    section("场景 2：只在导航进行中提醒（SpeechCenter）")
    let rig = VoiceRig(phone: false)
    let frames = [(0.0, bike(0.5)), (1.0, bike(0.5)), (2.0, bike(0.5))]
    for (time, sighting) in frames {
        rig.run(until: time + 0.3)
        check(rig.center.frame([sighting], capturedAt: time) == nil, "还没有导航：\(time) 秒的画面不提醒")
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
    expectEqual(spoken, ["Bicycle ahead."], "导航中提醒一次")
    let visualID = rig.link.clipsStarted.first { $0.text == "Bicycle ahead." }?.id
    expectEqual(visualID.map { $0 >> 14 }, 1, "视觉提醒的片段号类别是 1")
    rig.center.handle(["t": "nav", "status": "arrived", "name": "Butler Library", "trip": "T"])
    rig.run(until: 30)
    check(rig.center.frame([bike(0.5)], capturedAt: 30) == nil && rig.center.frame([bike(0.5)], capturedAt: 31) == nil,
          "到达以后不再提醒")
    check(rig.center.alerter.trackCount == 0, "到达时清空跟踪")
}
