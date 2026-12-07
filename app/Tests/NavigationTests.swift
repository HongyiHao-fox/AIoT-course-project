import Foundation

struct WalkEvent {
    let time: Double
    let kind: String
    let point: LatLng
    let accuracy: Double
    let age: Double
    let text: String
    let label: String
    let cloud: [[String: Any]]?
}

struct WalkFixture {
    let place: Place
    let route: WalkRoute
    let events: [WalkEvent]

    init(url: URL) throws {
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as! [String: Any]
        let place = json["place"] as! [String: Any]
        self.place = Place(
            name: place["name"] as! String,
            location: LatLng(lat: place["lat"] as! Double, lng: place["lng"] as! Double)
        )
        let route = json["route"] as! [String: Any]
        let steps = (route["steps"] as! [[String: Any]]).map { step -> RouteStep in
            func point(_ value: Any?) -> LatLng? {
                guard let dict = value as? [String: Any] else { return nil }
                return LatLng(lat: dict["latitude"] as! Double, lng: dict["longitude"] as! Double)
            }
            return RouteStep(
                maneuver: step["maneuver"] as! String,
                instruction: step["instruction"] as! String,
                notes: step["notes"] as! [String],
                distanceM: step["distance_m"] as! Int,
                start: point(step["start"]),
                end: point(step["end"]),
                polyline: (step["polyline"] as! [[Double]]).map { LatLng(lat: $0[0], lng: $0[1]) }
            )
        }
        self.route = WalkRoute(distanceM: route["distance_m"] as! Int, steps: steps)
        events = (json["events"] as! [[String: Any]]).map { event in
            WalkEvent(
                time: event["t"] as! Double,
                kind: event["kind"] as! String,
                point: LatLng(lat: event["lat"] as? Double ?? 0, lng: event["lng"] as? Double ?? 0),
                accuracy: (event["acc"] as? NSNumber)?.doubleValue ?? 0,
                age: (event["age"] as? NSNumber)?.doubleValue ?? 0,
                text: event["text"] as? String ?? "",
                label: event["label"] as? String ?? "",
                cloud: event["cloud"] as? [[String: Any]]
            )
        }
    }
}

let walkExpected = [
    "Route to Butler Library: 240 meters, about 3 minutes.",
    "Head north on Broadway.",
    "In 20 meters, turn left.",
    "Turn left.",
    "In 20 meters, turn left. Take the stairs.",
    "Turn left. Take the stairs.",
    "You’ve arrived at Butler Library.",
]

struct TimelineRow {
    let time: Double
    let label: String
    let said: [String]
}

func printTimeline(_ rows: [TimelineRow]) {
    var quiet = 0
    for row in rows {
        if row.said.isEmpty && !row.label.contains("丢弃") && !row.label.contains("停留") && !row.label.contains("漂移")
            && !row.label.contains("到达后") {
            quiet += 1
            continue
        }
        if quiet > 0 {
            print("        （\(quiet) 个正常 GPS，不说话）")
            quiet = 0
        }
        let said = row.said.isEmpty ? "—" : row.said.map { "\"\($0)\"" }.joined(separator: " ")
        print(String(format: "  %6.1f s  %@  →  %@", row.time, row.label, said))
    }
    if quiet > 0 { print("        （\(quiet) 个正常 GPS，不说话）") }
}

// 场景 1：本机导航（LocalNavigator + Google 假数据）
func walkLocal(_ fixture: WalkFixture, traces: URL?) async throws -> (rows: [TimelineRow], rig: VoiceRig, maps: FakeMaps) {
    let rig = VoiceRig()
    let maps = FakeMaps(place: fixture.place) { _ in fixture.route }
    let navigator = LocalNavigator { maps }
    var rows: [TimelineRow] = []
    for event in fixture.events {
        rig.run(until: event.time)
        var messages: [[String: Any]]
        var label = event.label
        if event.kind == "dest" {
            messages = try await navigator.setDestination(heard: event.text)
            label += "（\(event.text)）"
        } else {
            let fix = FixFilter.check(lat: event.point.lat, lng: event.point.lng, accuracy: event.accuracy, age: event.age)
            guard fix == .ok else {
                rows.append(TimelineRow(time: event.time, label: "\(label)（\(fix.reason)，丢弃）", said: []))
                check(event.cloud == nil, "Python 那边也认为「\(event.label)」不能用")
                continue
            }
            messages = try await navigator.updateLocation(event.point, accuracy: event.accuracy)
        }
        let said = messages.flatMap { rig.center.handle($0) }
        rows.append(TimelineRow(time: event.time, label: label, said: said))
    }
    rig.run(until: (fixture.events.last?.time ?? 0) + 20)
    rig.link.writeTrace("walk_local", expect: ["heard": walkExpected], to: traces)
    return (rows, rig, maps)
}

// 场景 1：云端导航（server/app.py 对同一条轨迹的回复）
func walkCloud(_ fixture: WalkFixture) -> [TimelineRow] {
    let rig = VoiceRig()
    var rows: [TimelineRow] = []
    for event in fixture.events {
        rig.run(until: event.time)
        guard let messages = event.cloud else {
            rows.append(TimelineRow(time: event.time, label: event.label + "（没有发给云端）", said: []))
            continue
        }
        rows.append(TimelineRow(time: event.time, label: event.label, said: messages.flatMap { rig.center.handle($0) }))
    }
    return rows
}

func navigationTests(fixture: WalkFixture, traces: URL?) async throws {
    section("场景 1（本机导航）：直行、接近路口、原地停留、坏定位、路口漂移、连续两个左转、到达")
    let local = try await walkLocal(fixture, traces: traces)
    printTimeline(local.rows)
    let said = local.rows.flatMap(\.said)
    expectEqual(said, walkExpected, "本机导航：播报的英文句子和顺序")
    expectEqual(Set(said).count, said.count, "本机导航：没有重复的句子")
    expectEqual(local.rig.sentTexts, walkExpected, "本机导航：发给 ESP32 扬声器的句子和顺序")
    expectEqual(local.rig.phoneSaid.map(\.text), walkExpected, "本机导航：iPhone 上说的句子和顺序")
    expectEqual(local.maps.searches, 1, "整个过程只搜索一次地点")
    expectEqual(local.maps.routeCalls, 1, "整个过程只请求一次路线（原地停留、漂移都不重算）")
    let reminder = local.rows.first { $0.said.contains("In 20 meters, turn left.") }
    check(reminder?.label.contains("接近第一个路口") == true, "第一个转弯提醒在剩 19 米时说（\(reminder?.label ?? "没有")）")
    let arrival = local.rows.first { $0.said.contains("You’ve arrived at Butler Library.") }
    check(arrival?.label.contains("到达") == true, "到达时说 You’ve arrived（\(arrival?.label ?? "没有")）")

    section("场景 1（云端导航）：同一条轨迹交给 server/app.py，回复送进同一个播报流程")
    let cloud = walkCloud(fixture)
    printTimeline(cloud)
    expectEqual(cloud.flatMap(\.said), walkExpected, "云端导航：播报的英文句子和顺序和本机一样")
    for (a, b) in zip(local.rows, cloud) where a.said != b.said {
        failures.append("本机和云端在 \(a.time) 秒说的不一样：\(a.said) / \(b.said)")
    }

    section("LocalNavigator：行程、路线、步骤编号")
    try await navigatorUnitTests(fixture)

    section("GPS 过滤（FixFilter）")
    expectEqual(FixFilter.check(lat: 40.8, lng: -73.96, accuracy: 5, age: 1), .ok, "正常定位")
    expectEqual(FixFilter.check(lat: 40.8, lng: -73.96, accuracy: -1, age: 1), .invalid, "精度小于 0（无效）")
    expectEqual(FixFilter.check(lat: 0, lng: 0, accuracy: 5, age: nil), .invalid, "坐标 0,0")
    expectEqual(FixFilter.check(lat: 95, lng: -73.96, accuracy: 5, age: nil), .invalid, "纬度超出范围")
    expectEqual(FixFilter.check(lat: .nan, lng: -73.96, accuracy: 5, age: nil), .invalid, "NaN")
    expectEqual(FixFilter.check(lat: 40.8, lng: -73.96, accuracy: 66, age: 1), .inaccurate, "精度 ±66 米")
    expectEqual(FixFilter.check(lat: 40.8, lng: -73.96, accuracy: 65, age: 1), .ok, "精度 ±65 米（边界）")
    expectEqual(FixFilter.check(lat: 40.8, lng: -73.96, accuracy: 5, age: 11), .stale, "11 秒前的定位")
    expectEqual(FixFilter.check(lat: 40.8, lng: -73.96, accuracy: nil, age: nil), .ok, "ESP32 的 GPS 不带精度")
    expectEqual(FixFilter.check(lat: 40.8, lng: -73.96, accuracy: 5, age: 1, simulated: true), .simulated, "真实模式不用模拟位置")
    expectEqual(
        FixFilter.check(lat: 40.8, lng: -73.96, accuracy: 100, age: 1, simulated: true, allowSimulated: true), .ok,
        "测试模式接受模拟位置"
    )
}

func navigatorUnitTests(_ fixture: WalkFixture) async throws {
    let origin = fixture.route.steps[0].start!
    let maps = FakeMaps(place: fixture.place) { start in
        // 偏航重算时从当前位置直接走向终点
        start == origin ? fixture.route : WalkRoute(distanceM: 300, steps: [
            step("DEPART", "Head west on W 120th St", from: start, to: fixture.route.steps.last!.end!),
        ])
    }
    let navigator = LocalNavigator { maps }

    let waiting = try await navigator.setDestination(heard: "Take me to Butler Library")
    expectEqual(waiting.map { $0["status"] as? String ?? "" }, ["", "waiting_for_gps", "waiting_for_gps"], "没有 GPS 时等待")
    let trip1 = waiting[1]["trip"] as? String
    expectEqual(trip1, "L1", "第一个行程编号")
    expectEqual(waiting[2]["trip"] as? String, trip1, "nav 和 dest 同一个行程")

    let first = try await navigator.updateLocation(origin, accuracy: 5)
    expectEqual(first.map { $0["t"] as? String ?? "" }, ["dest", "nav"], "第一次有 GPS：补发 dest，再给 nav")
    expectEqual(first[1]["route"] as? Int, 1, "第一条路线编号 1")
    expectEqual(first[1]["step"] as? Int, 0, "从第 0 步开始")

    let lost = offset(origin, north: 50, east: 200)
    _ = try await navigator.updateLocation(lost, accuracy: 5)
    expectEqual(maps.routeCalls, 1, "偏离一次先不重算（可能是 GPS 跳动）")
    let rerouted = try await navigator.updateLocation(lost, accuracy: 5)
    expectEqual(maps.routeCalls, 2, "连续偏离两次重新规划")
    expectEqual(rerouted.last?["route"] as? Int, 2, "重新规划后路线编号变成 2")
    expectEqual(rerouted.last?["trip"] as? String, trip1, "偏航重算不换行程")

    var announcer = RouteAnnouncer()
    for message in waiting + first { _ = announcer.handle(message) }
    let reroutePhrases = announcer.handle(rerouted.last!).map(\.text)
    expectEqual(reroutePhrases, ["Route updated. Head west on W 120th St."], "偏航重算后播报新路线")

    let end = fixture.route.steps.last!.end!
    let arrived = try await navigator.updateLocation(end, accuracy: 5)
    expectEqual(arrived.last?["status"] as? String, "arrived", "到达")
    let callsAtArrival = maps.routeCalls
    let after = try await navigator.updateLocation(offset(end, north: 300), accuracy: 5)
    expectEqual(after.last?["status"] as? String, "arrived", "到达以后走远仍然是到达（行程结束）")
    expectEqual(maps.routeCalls, callsAtArrival, "到达以后不再请求 Google")

    let second = try await navigator.setDestination(heard: "Take me to Low Library")
    expectEqual(second[1]["trip"] as? String, "L2", "换目的地换行程编号")
    let unclear = try await navigator.setDestination(heard: "   ")
    expectEqual(unclear.last?["status"] as? String, "not_understood", "没听清")
    let still = try await navigator.updateLocation(origin, accuracy: 5)
    expectEqual(still.last?["trip"] as? String, "L2", "没听清不影响当前行程")

    expectEqual(navigator.endNavigation(), "L2", "结束导航返回行程编号")
    let ended = try await navigator.updateLocation(origin, accuracy: 5)
    expectEqual(ended.map { $0["status"] as? String ?? "" }, ["no_destination"], "结束以后没有目的地")
}

func announcerTests() {
    section("RouteAnnouncer：英文句子（需求里的例子）")
    var announcer = RouteAnnouncer()
    let trip = "T1"
    func nav(step: Int, now: String, inM: Int, next: String = "Turn left onto Broadway", route: Int = 1, extra: [String: Any] = [:]) -> [String] {
        var message: [String: Any] = [
            "t": "nav", "status": "ok", "trip": trip, "route": route, "step": step, "now": now,
            "in_m": inM, "left_m": inM + 100, "maneuver": "TURN_LEFT", "next": next,
        ]
        message.merge(extra) { $1 }
        return announcer.handle(message).map(\.text)
    }
    expectEqual(announcer.handle(["t": "dest", "status": "ok", "name": "Butler Library", "trip": trip]).map(\.text), [], "找到目的地先不说，等路线")
    expectEqual(nav(step: 0, now: "Head north on Amsterdam Ave", inM: 150),
                ["Route to Butler Library: 250 meters, about 3 minutes.", "Head north on Amsterdam Ave."], "路线就绪：概况 + 当前指令")
    expectEqual(nav(step: 0, now: "Head north on Amsterdam Ave", inM: 60), [], "同一步不重复")
    expectEqual(nav(step: 0, now: "Head north on Amsterdam Ave", inM: 19), ["In 20 meters, turn left onto Broadway."], "提前提醒")
    expectEqual(nav(step: 0, now: "Head north on Amsterdam Ave", inM: 12), [], "提醒只说一次")
    expectEqual(nav(step: 1, now: "Turn left onto Broadway", inM: 200, next: "Turn right onto W 116th St"),
                ["Turn left onto Broadway."], "进入转弯步骤")
    expectEqual(nav(step: 0, now: "Head north on Amsterdam Ave", inM: 5), [], "旧步骤的消息（GPS 抖回去）也不重复")
    expectEqual(announcer.handle(["t": "nav", "status": "arrived", "name": "Butler Library", "trip": trip]).map(\.text),
                ["You’ve arrived at Butler Library."], "到达")
    expectEqual(announcer.handle(["t": "nav", "status": "arrived", "name": "Butler Library", "trip": trip]).map(\.text), [], "到达只说一次")
    expectEqual(nav(step: 1, now: "Turn left onto Broadway", inM: 30), [], "到达以后同一行程的指令不再说")

    var other = RouteAnnouncer()
    expectEqual(other.handle(["t": "dest", "status": "waiting_for_gps", "trip": "A"]).map(\.text), ["Got it. Waiting for GPS."], "等待定位")
    expectEqual(other.handle(["t": "nav", "status": "waiting_for_gps", "trip": "A"]).map(\.text), [], "等待定位只说一次")
    expectEqual(other.handle(["t": "nav", "status": "route_not_found", "trip": "A"]).map(\.text), ["Sorry, no walking route was found."], "找不到路线")
    expectEqual(other.handle(["t": "nav", "status": "route_not_found", "trip": "A"]).map(\.text), [], "路线错误只说一次")
    expectEqual(other.handle(["t": "dest", "status": "place_not_found", "trip": "B"]).map(\.text),
                ["Sorry, I couldn’t find that place. Please try again."], "找不到地点")
    expectEqual(other.handle(["t": "nav", "status": "place_not_found", "trip": "B"]).map(\.text), [], "dest 和 nav 都说找不到地点时只说一次")
    expectEqual(other.handle(["t": "dest", "status": "not_understood"]).map(\.text),
                ["Sorry, I didn’t catch that. Please say it again."], "没听清")
    expectEqual(other.handle(["t": "nav", "status": "ok", "trip": "A", "route": 1, "step": 0, "now": "Head west", "in_m": 80]).map(\.text),
                [], "换了行程以后，迟到的旧行程消息不播")
    expectEqual(other.end().map(\.text), ["Navigation ended."], "结束导航")
    expectEqual(other.end().map(\.text), [], "没有行程时结束不说话")

    section("RouteAnnouncer：旧版云端消息（没有 trip/route/step）按文字去重")
    var legacy = RouteAnnouncer()
    _ = legacy.handle(["t": "dest", "status": "ok", "name": "Butler Library"])
    expectEqual(legacy.handle(["t": "nav", "status": "ok", "now": "Head north", "in_m": 50, "left_m": 120, "next": "Turn left"]).map(\.text),
                ["Route to Butler Library: 120 meters, about 2 minutes.", "Head north."], "旧消息也有概况和指令")
    expectEqual(legacy.handle(["t": "nav", "status": "ok", "now": "Head north", "in_m": 45, "left_m": 115, "next": "Turn left"]).map(\.text),
                [], "旧消息同样不重复")

    section("距离和时间的说法")
    expectEqual(RouteAnnouncer.distanceText(43), "45 meters", "100 米以内按 5 米")
    expectEqual(RouteAnnouncer.distanceText(242), "240 meters", "1 公里以内按 10 米")
    expectEqual(RouteAnnouncer.distanceText(996), "1 kilometer", "接近 1 公里")
    expectEqual(RouteAnnouncer.distanceText(1234), "1.2 kilometers", "公里一位小数")
    expectEqual(RouteAnnouncer.distanceText(2000), "2 kilometers", "整公里")
    expectEqual(RouteAnnouncer.reminderMeters(18), 20, "提醒距离按 5 米取整")
    expectEqual(RouteAnnouncer.reminderMeters(2), 5, "提醒距离至少 5 米")
    expectEqual(RouteAnnouncer.overview("Low Library", leftM: 40), "Route to Low Library: 40 meters, about 1 minute.", "1 分钟用单数")
    expectEqual(RouteAnnouncer.overview("New York University", leftM: 10_400),
                "Route to New York University: 10.4 kilometers, about 2 hours 10 minutes.", "超过一小时用小时（真机测试里的 NYU）")
    expectEqual(RouteAnnouncer.durationText(Int(59 * RouteAnnouncer.metersPerMinute)), "about 59 minutes", "59 分钟还说分钟")
    expectEqual(RouteAnnouncer.durationText(Int(61 * RouteAnnouncer.metersPerMinute)), "about 1 hour", "1 小时用单数，分钟按 5 分钟取整")
}

// 假的语音识别：按顺序返回准备好的结果
final class FakeTranscriber: Transcriber {
    var results: [Result<String, Error>]
    private(set) var received: [Data] = []

    init(_ results: [Result<String, Error>]) {
        self.results = results
    }

    func transcribe(wav: Data) async throws -> String {
        received.append(wav)
        return try results.removeFirst().get()
    }
}

func recordingTests(_ fixture: WalkFixture) async throws {
    section("本机识别 ESP32 的录音（假的识别器）")
    let origin = fixture.route.steps[0].start!
    let navigator = LocalNavigator { FakeMaps(place: fixture.place) { _ in fixture.route } }
    _ = try await navigator.updateLocation(origin, accuracy: 5)
    let wav = WAV.wrap(pcm: Data(count: 32_000), sampleRate: 16000, bitsPerSample: 16, channels: 1)
    let transcriber = FakeTranscriber([
        .success("Take me to the Butler Library."),
        .success(""),
        .failure(TranscribeError.notAllowed),
    ])
    var errors: [String] = []

    let found = try await navigator.setDestination(recording: wav, transcriber: transcriber) { errors.append($0.localizedDescription) }
    expectEqual(found.map { $0["t"] as? String ?? "" }, ["heard", "dest", "nav"], "识别出目的地：听到、目的地、第一条指令")
    expectEqual(found[0]["text"] as? String, "Take me to the Butler Library.", "听到的原话发给 ESP32")
    expectEqual(found[1]["status"] as? String, "ok", "找到目的地")
    expectEqual(found[1]["trip"] as? String, "L1", "新行程")
    expectEqual(transcriber.received, [wav], "录音原样交给识别器")

    let silent = try await navigator.setDestination(recording: wav, transcriber: transcriber) { errors.append($0.localizedDescription) }
    expectEqual(silent.last?["status"] as? String, "not_understood", "录音里没人说话：没听清")

    let denied = try await navigator.setDestination(recording: wav, transcriber: transcriber) { errors.append($0.localizedDescription) }
    expectEqual(denied.last?["status"] as? String, "not_understood", "识别出错也当成没听清，用户会听到请再说一次")
    expectEqual(errors, [TranscribeError.notAllowed.localizedDescription], "出错原因交给日志，只有出错那一次")

    let still = try await navigator.updateLocation(origin, accuracy: 5)
    expectEqual(still.last?["trip"] as? String, "L1", "没听清不影响当前行程")

    var announcer = RouteAnnouncer()
    let phrases = denied.flatMap { announcer.handle($0) }.map(\.text)
    check(phrases.count == 1 && !containsCJK(phrases[0]), "没听清的提示是一句英文：\(phrases)")

    section("录音音量")
    expectEqual(WAV.level(pcm16: Data(count: 3200)).peak, 0, "全是 0 的录音音量是 0")
    var pcm = Data()
    for sample: Int16 in [16384, -16384, 16384, -16384] { pcm.appendLittleEndian(UInt16(bitPattern: sample)) }
    let level = WAV.level(pcm16: pcm)
    check(abs(level.peak - 0.5) < 0.001 && abs(level.rms - 0.5) < 0.001, "半量程方波：峰值和均方根都是 50%：\(level)")
    var collector = AudioCollector()
    collector.start(["rate": 16000, "bits": 16, "ch": 1, "bytes": pcm.count])
    collector.append(pcm)
    let clip = collector.finish()
    check(abs((clip?.peak ?? 0) - 0.5) < 0.001, "收完的录音带音量")
}
