import Foundation

// Test utilities: assertions, a discrete-event clock, mock Google responses, a simulated BLE link, and trace output.

var passed = 0
var failures: [String] = []
// Sentences actually passed to TTS; Scenario 5 checks that they contain no Chinese.
var spokenTexts: [String] = []

func check(_ condition: Bool, _ message: String, line: Int = #line) {
    if condition {
        passed += 1
    } else {
        failures.append("line \(line): \(message)")
        print("  ✗ \(message)")
    }
}

func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String, line: Int = #line) {
    if actual == expected {
        passed += 1
    } else {
        failures.append("line \(line): \(message)")
        print("  ✗ \(message)\n      expected: \(expected)\n      actual: \(actual)")
    }
}

func section(_ title: String) {
    print("\n== \(title)")
}

func containsCJK(_ text: String) -> Bool {
    text.unicodeScalars.contains { (0x3000...0x9FFF).contains($0.value) || (0xFF00...0xFFEF).contains($0.value) }
}

// Offset a point by a given distance on a plane.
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

// Discrete-event simulation that executes scheduled actions in time order.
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

// Fake speech synthesis stores the text in the PCM (null-terminated and repeated) so ESP32 replay tests can identify each sentence.
// Estimate duration at 0.07 seconds per character, close to a natural English speaking rate.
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

// Simulate iPhone-to-ESP32 BLE: write 182-byte SPEAKER packets every 11.4 ms (about 16 KB/s).
// RX messages are acknowledged and arrive after speech data because writes wait for connection events; record all arrivals in order.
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

    // Bluetooth accepted every byte of this sentence.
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

    // ESP32-side events (such as emergency alerts), used during replay.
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
        // Match BLEManager: check before the final packet and truncate expired sentences.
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

    // Write JSON lines: the first line contains expected speech; remaining events are ordered by ESP32 arrival time.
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

// Connect SpeechCenter to a simulated clock, fake TTS, simulated BLE, and fake iPhone playback; record who said what and when.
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
        // Match Bridge: send hello after connecting.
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
