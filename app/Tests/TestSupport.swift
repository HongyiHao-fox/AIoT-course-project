import Foundation

// 测试用的小工具：断言、离散事件模拟时钟、假的 Google、模拟的 BLE 链路和轨迹输出

var passed = 0
var failures: [String] = []
// 所有测试里真正送进 TTS 的句子（场景 5 检查里面没有中文）
var spokenTexts: [String] = []

func check(_ condition: Bool, _ message: String, line: Int = #line) {
    if condition {
        passed += 1
    } else {
        failures.append("第 \(line) 行：\(message)")
        print("  ✗ \(message)")
    }
}

func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String, line: Int = #line) {
    if actual == expected {
        passed += 1
    } else {
        failures.append("第 \(line) 行：\(message)")
        print("  ✗ \(message)\n      期望：\(expected)\n      实际：\(actual)")
    }
}

func section(_ title: String) {
    print("\n== \(title)")
}

func containsCJK(_ text: String) -> Bool {
    text.unicodeScalars.contains { (0x3000...0x9FFF).contains($0.value) || (0xFF00...0xFFEF).contains($0.value) }
}

// 平面上偏移若干米
func offset(_ point: LatLng, north: Double = 0, east: Double = 0) -> LatLng {
    LatLng(
        lat: point.lat + north / 111_320,
        lng: point.lng + east / (111_320 * cos(point.lat * .pi / 180))
    )
}

func step(_ maneuver: String, _ instruction: String, notes: [String] = [], from start: LatLng, to end: LatLng) -> RouteStep {
    RouteStep(
        maneuver: maneuver, instruction: instruction, notes: notes,
        distanceM: Int(Geo.haversineM(start, end).rounded()), start: start, end: end, polyline: [start, end]
    )
}

final class FakeMaps: MapsService {
    var place: Place?
    var route: (LatLng) -> WalkRoute?
    private(set) var searches = 0
    private(set) var routeCalls = 0

    init(place: Place?, route: @escaping (LatLng) -> WalkRoute?) {
        self.place = place
        self.route = route
    }

    func searchPlace(_ query: String, near origin: LatLng) async throws -> Place? {
        searches += 1
        return place
    }

    func walkRoute(from origin: LatLng, to destination: LatLng) async throws -> WalkRoute? {
        routeCalls += 1
        return route(origin)
    }
}

// 离散事件模拟：按时间顺序执行登记的动作
final class Sim {
    private(set) var now: TimeInterval = 0
    private var events: [(time: TimeInterval, order: Int, action: () -> Void)] = []
    private var counter = 0

    func at(_ time: TimeInterval, _ action: @escaping () -> Void) {
        counter += 1
        events.append((time, counter, action))
    }

    func after(_ delay: TimeInterval, _ action: @escaping () -> Void) {
        at(now + delay, action)
    }

    func run(until end: TimeInterval) {
        while let index = events.indices.min(by: { (events[$0].time, events[$0].order) < (events[$1].time, events[$1].order) }),
              events[index].time <= end {
            let event = events.remove(at: index)
            now = max(now, event.time)
            event.action()
        }
        now = max(now, end)
    }
}

// 假的语音合成：PCM 里放的是文字本身（以 0 结尾，重复填满），ESP32 那边的回放测试能认出是哪一句。
// 时长按每个字符 0.07 秒估算，和真实英文语速差不多
enum FakeTTS {
    static let secondsPerCharacter = 0.07
    static let bytesPerSecond = 16_000.0

    static func seconds(_ text: String) -> Double {
        Double(text.count) * secondsPerCharacter
    }

    static func pcm(_ text: String) -> Data {
        var count = Int(seconds(text) * bytesPerSecond)
        count -= count % 2
        let pattern = Array(text.utf8) + [0]
        return Data((0..<count).map { pattern[$0 % pattern.count] })
    }
}

// 模拟 iPhone → ESP32 的 BLE：SPEAKER 每 11.4 ms 写一包 182 字节（约 16 KB/s），
// RX 消息带确认，比语音数据晚到（写请求要等连接事件）。所有到达 ESP32 的东西按到达时间记进轨迹
final class SimLink: SpeakerLink {
    let sim: Sim
    var onClipSent: ((UInt16) -> Void)?
    var clipMayFinish: ((UInt16) -> Bool)?
    var connected = true
    var version = 2
    var chunkSize = 182
    var chunkInterval = 0.0114
    var speakerLatency = 0.01
    var rxLatency = 0.03
    private(set) var records: [(time: TimeInterval, order: Int, record: [String: Any])] = []
    private(set) var clipsStarted: [(id: UInt16, text: String)] = []
    private(set) var commands: [[String: Any]] = []
    private var outbox = SpeakerOutbox()
    private var offsets: [UInt16: Int] = [:]
    private var sizes: [UInt16: Int] = [:]
    private var pumping = false
    private var rxIssued = 0
    private var rxAcked = 0
    private var holdUntil: Int?
    private var order = 0
    var textOf: (UInt16) -> String = { "#\($0)" }

    init(sim: Sim) {
        self.sim = sim
    }

    var speechReady: Bool { connected }
    var canAbortClips: Bool { version >= 2 }

    func sendClip(id: UInt16, stream: Data) {
        guard connected else { return }
        outbox.add(id: id, stream: stream, chunkSize: chunkSize)
        offsets[id] = 0
        sizes[id] = stream.count
        clipsStarted.append((id, textOf(id)))
        record(sim.now + speakerLatency, ["op": "clip", "id": Int(id), "stream": stream.base64EncodedString()])
        pump()
    }

    func abortClip(id: UInt16) -> ClipAbort {
        outbox.abort(id: id)
    }

    // 这一句的每个字节都交给蓝牙了
    func fullySent(_ id: UInt16) -> Bool {
        offsets[id] != nil && offsets[id] == sizes[id]
    }

    func sendSpeechCommand(_ message: [String: Any], holdAudio: Bool) {
        sendRX(message)
        if holdAudio { holdUntil = rxIssued }
    }

    func sendRX(_ message: [String: Any]) {
        guard connected else { return }
        commands.append(message)
        rxIssued += 1
        let number = rxIssued
        record(sim.now + rxLatency, ["op": "rx", "line": String(decoding: DeviceMessage.encode(message), as: UTF8.self)])
        sim.after(2 * rxLatency) { [weak self] in
            guard let self, self.connected else { return }
            self.rxAcked = max(self.rxAcked, number)
            if let hold = self.holdUntil, self.rxAcked >= hold {
                self.holdUntil = nil
                self.pump()
            }
        }
    }

    // ESP32 那边的事件（紧急告警），回放时用
    func boardEvent(at time: TimeInterval, _ event: [String: Any]) {
        record(time, event)
    }

    func disconnect() {
        connected = false
        outbox.removeAll()
        holdUntil = nil
        record(sim.now, ["op": "disconnect"])
    }

    func connect() {
        connected = true
        rxIssued = 0
        rxAcked = 0
        record(sim.now, ["op": "connect"])
    }

    private func pump() {
        guard !pumping else { return }
        pumping = true
        sim.after(0) { [weak self] in self?.tick() }
    }

    private func tick() {
        pumping = false
        guard connected, holdUntil == nil, let upcoming = outbox.upcoming else { return }
        // 和 BLEManager 一样：最后一包之前问一次，过期的句子被截断
        if upcoming.last, clipMayFinish?(upcoming.id) == false, outbox.upcoming?.id != upcoming.id {
            pump()
            return
        }
        guard let next = outbox.next() else { return }
        let start = offsets[next.id] ?? 0
        offsets[next.id] = start + next.chunk.count
        record(sim.now + speakerLatency, ["op": "speaker", "id": Int(next.id), "start": start, "end": start + next.chunk.count])
        if next.last { onClipSent?(next.id) }
        pumping = true
        sim.after(chunkInterval) { [weak self] in self?.tick() }
    }

    private func record(_ time: TimeInterval, _ record: [String: Any]) {
        order += 1
        records.append((time, order, record))
    }

    // 写成 JSON 行：第一行是期望听到的内容，后面按到达 ESP32 的时间排序
    func writeTrace(_ name: String, expect: [String: Any], to directory: URL?) {
        guard let directory else { return }
        var lines = [expect.merging(["op": "expect"]) { $1 }]
        for entry in records.sorted(by: { ($0.time, $0.order) < ($1.time, $1.order) }) {
            lines.append(entry.record.merging(["t": (entry.time * 1000).rounded() / 1000]) { $1 })
        }
        let text = lines.map { String(decoding: try! JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]), as: UTF8.self) }
            .joined(separator: "\n") + "\n"
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try! text.write(to: directory.appendingPathComponent("\(name).jsonl"), atomically: true, encoding: .utf8)
    }
}

// 把 SpeechCenter 接到模拟时钟、假的 TTS、模拟 BLE 和假的 iPhone 播放上，记录谁在什么时候说了什么
final class VoiceRig {
    let sim = Sim()
    let link: SimLink
    let center = SpeechCenter()
    private(set) var phoneSaid: [(time: TimeInterval, text: String)] = []
    private(set) var phoneStopped: [(time: TimeInterval, text: String)] = []
    private(set) var logs: [String] = []
    var renderDelay = 0.15

    init(phone: Bool = true) {
        link = SimLink(sim: sim)
        center.clock = { [unowned self] in self.sim.now }
        center.phoneEnabled = { phone }
        center.log = { [unowned self] line in
            self.logs.append(String(format: "%7.2f  %@", self.sim.now, line))
            if line.hasPrefix("Announcing: ") { spokenTexts.append(String(line.dropFirst("Announcing: ".count))) }
        }
        center.device.link = link
        link.onClipSent = { [unowned self] id in self.center.device.clipSent(id) }
        link.clipMayFinish = { [unowned self] id in self.center.device.mayFinish(id) }
        link.textOf = { [unowned self] id in self.center.device.text(for: id) ?? "#\(id)" }
        center.device.render = { [unowned self] text, done in
            self.sim.after(self.renderDelay) { done(FakeTTS.pcm(text)) }
        }
        center.phone.start = { [unowned self] item, token in
            self.phoneSaid.append((self.sim.now, item.text))
            self.sim.after(FakeTTS.seconds(item.text)) { self.center.phone.finished(token: token) }
        }
        center.phone.stop = { [unowned self] in
            if let current = self.phoneSaid.last { self.phoneStopped.append((self.sim.now, current.text)) }
        }
        // 和 Bridge 一样：连上以后先发 hello
        link.sendRX(["t": "hello", "v": 2])
    }

    func reconnect() {
        link.connect()
        link.sendRX(["t": "hello", "v": 2])
        center.linkChanged(ready: true)
    }

    func disconnect() {
        link.disconnect()
        center.linkChanged(ready: false)
    }

    var sentTexts: [String] { link.clipsStarted.map(\.text) }

    func run(until time: TimeInterval) {
        sim.run(until: time)
    }
}
