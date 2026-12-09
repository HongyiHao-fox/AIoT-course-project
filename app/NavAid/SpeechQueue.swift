import Foundation

// Route speech (turns, arrival, errors, and test playback) takes priority over YOLO visual alerts.
enum SpeechKind: UInt16 {
    case route = 0
    case visual = 1
}

// See RouteAnnouncer.isCurrent for when a sentence remains valid for the current navigation state.
enum SpeechScope: Equatable {
    case always
    case trip(String)
    case waiting(String)
    case route(String, Int)
    case step(String, Int, Int)
    case navigating(String)
}

struct Announcement {
    let serial: Int
    let text: String
    let kind: SpeechKind
    let scope: SpeechScope
    let expires: TimeInterval?
}

// Route speech precedes all visual alerts; items of the same class are spoken FIFO.
struct AnnouncementQueue {
    static let limit = 6

    private(set) var items: [Announcement] = []

    var isEmpty: Bool { items.isEmpty }

    mutating func push(_ item: Announcement) {
        if item.kind == .route, let index = items.firstIndex(where: { $0.kind == .visual }) {
            items.insert(item, at: index)
        } else {
            items.append(item)
        }
        // If the queue is too large, discard the oldest visual alert first.
        while items.count > Self.limit {
            items.remove(at: items.firstIndex(where: { $0.kind == .visual }) ?? 0)
        }
    }

    // Put interrupted but still valid speech back at the front of its class.
    mutating func pushFront(_ item: Announcement) {
        if item.kind == .route {
            items.insert(item, at: 0)
        } else {
            items.insert(item, at: items.firstIndex(where: { $0.kind == .visual }) ?? items.count)
        }
    }

    mutating func pop(where isValid: (Announcement) -> Bool) -> Announcement? {
        while !items.isEmpty {
            let item = items.removeFirst()
            if isValid(item) { return item }
        }
        return nil
    }

    // Remove and return items for which keep returns false.
    mutating func prune(keeping keep: (Announcement) -> Bool) -> [Announcement] {
        let removed = items.filter { !keep($0) }
        if !removed.isEmpty { items.removeAll { !keep($0) } }
        return removed
    }

    mutating func removeAll() {
        items.removeAll()
    }
}

// The iPhone speaks one sentence at a time. Do not start expired items; stop active speech only when navigation state changes.
// Let speech that expires by time finish to avoid cutting off a sentence.
final class PhoneVoice {
    var isValid: (Announcement) -> Bool = { _ in true }
    var isInScope: (Announcement) -> Bool = { _ in true }
    // The token identifies this utterance and is returned through finished(token:) when it ends or is stopped.
    var start: (Announcement, Int) -> Void = { _, _ in }
    var stop: () -> Void = {}
    var log: (String) -> Void = { _ in }

    private(set) var queue = AnnouncementQueue()
    private(set) var speaking: Announcement?
    private(set) var held = false
    private var token = 0

    func enqueue(_ item: Announcement) {
        queue.push(item)
        // Stop an active visual alert when route speech arrives; resume it later if it is still valid.
        if item.kind == .route, let current = speaking, current.kind == .visual {
            speaking = nil
            queue.push(current)
            stop()
        }
        next()
    }

    func refresh() {
        for item in queue.prune(keeping: isValid) { log("Dropped expired speech (iPhone): \(item.text)") }
        if let current = speaking, !isInScope(current) {
            speaking = nil
            log("Stopped expired speech (iPhone): \(current.text)")
            stop()
        }
        next()
    }

    // Called when speech finishes or stops; mismatched tokens belong to an earlier utterance.
    func finished(token: Int) {
        guard speaking != nil, token == self.token else { return }
        speaking = nil
        next()
    }

    // Stop iPhone speech during an ESP32 emergency; resume interrupted route speech later, but do not replay visual alerts.
    func hold(_ on: Bool) {
        guard on != held else { return }
        held = on
        if on {
            if let current = speaking {
                speaking = nil
                if current.kind == .route { queue.pushFront(current) }
                stop()
            }
            _ = queue.prune { $0.kind == .route }
        } else {
            refresh()
        }
    }

    private func next() {
        guard !held, speaking == nil, let item = queue.pop(where: isValid) else { return }
        speaking = item
        token += 1
        start(item, token)
    }
}

enum ClipAbort: Equatable {
    case notQueued
    case unsent
    case partial(Int)
}

// Bluetooth link for sending speech to the ESP32 (BLEManager in the app, a fake in tests).
protocol SpeakerLink: AnyObject {
    var speechReady: Bool { get }
    // Firmware replied with hello v2 and supports speech_cancel and playback events.
    var canAbortClips: Bool { get }
    func sendClip(id: UInt16, stream: Data)
    func abortClip(id: UInt16) -> ClipAbort
    // holdAudio prevents further speech data until the RX message is acknowledged, so the ESP32 knows where to truncate.
    func sendSpeechCommand(_ message: [String: Any], holdAudio: Bool)
}

// ESP32 speaker send queue: synthesize and send one sentence at a time.
// Drop expired sentences, truncate in-flight ones and notify the ESP32, and cancel sentences already sent.
final class DeviceVoice {
    static let boardMemory = 8

    weak var link: SpeakerLink?
    var isValid: (Announcement) -> Bool = { _ in true }
    // For sentences already sent, check navigation state only. The ESP32 expires queued visual alerts by age,
    // while allowing playback that has started to finish.
    var isInScope: (Announcement) -> Bool = { _ in true }
    var render: (String, @escaping (Data?) -> Void) -> Void = { _, done in done(nil) }
    var log: (String) -> Void = { _ in }
    var sampleRate = 8000

    private(set) var queue = AnnouncementQueue()
    private var rendering: Announcement?
    private var renderToken = 0
    private var sending: (item: Announcement, id: UInt16)?
    // Fully sent clips awaiting playback completion (tracked only with newer firmware).
    private var onBoard: [(id: UInt16, item: Announcement)] = []
    private var sequence: UInt16 = 0
    private var texts: [UInt16: String] = [:]

    func text(for id: UInt16) -> String? {
        texts[id]
    }

    func enqueue(_ item: Announcement) {
        queue.push(item)
        if item.kind == .route { preemptVisual() }
        pump()
    }

    // When navigation state changes, drop, stop, or cancel sentences that are no longer valid.
    func refresh() {
        dropStale()
        if let current = sending, !isValid(current.item), stop(current) {
            log("Stopped sending expired speech: \(current.item.text)")
        }
        let stale = onBoard.filter { !isInScope($0.item) }
        if !stale.isEmpty {
            onBoard.removeAll { entry in stale.contains { $0.id == entry.id } }
            link?.sendSpeechCommand(["t": "speech_cancel", "ids": stale.map { Int($0.id) }], holdAudio: false)
            for entry in stale { log("Cancelled expired speech on the ESP32: \(entry.item.text)") }
        }
        pump()
    }

    // Before sending the final packet, stop expired speech; the ESP32 discards incomplete clips instead of playing half a sentence.
    func mayFinish(_ id: UInt16) -> Bool {
        guard let current = sending, current.id == id, !isValid(current.item) else { return true }
        guard stop(current) else { return true }  // Older firmware cannot truncate, so finish sending the clip.
        log("Stopped sending expired speech: \(current.item.text)")
        pump()
        return false
    }

    // Bluetooth accepted the final packet of this sentence.
    func clipSent(_ id: UInt16) {
        guard let current = sending, current.id == id else { return }
        sending = nil
        if let link, link.canAbortClips {
            if isInScope(current.item) {
                onBoard.append((id, current.item))
                if onBoard.count > Self.boardMemory { onBoard.removeFirst(onBoard.count - Self.boardMemory) }
            } else {
                link.sendSpeechCommand(["t": "speech_cancel", "ids": [Int(id)]], holdAudio: false)
            }
        }
        pump()
    }

    // The ESP32 reported that a sentence finished playing or was discarded.
    func boardEvent(id: UInt16, state: String) {
        if state == "done" || state == "drop" {
            onBoard.removeAll { $0.id == id }
        }
    }

    // On disconnect, the ESP32 discards speech from this connection; resend valid route speech that was incomplete or unplayed.
    func linkLost() {
        var resend = onBoard.map(\.item)
        if let current = sending { resend.append(current.item) }
        sending = nil
        onBoard.removeAll()
        for item in resend.reversed() where item.kind == .route && isValid(item) {
            queue.pushFront(item)
        }
    }

    func pump() {
        guard rendering == nil, sending == nil, let link, link.speechReady else { return }
        dropStale()
        guard let next = queue.pop(where: isValid) else { return }
        rendering = next
        renderToken += 1
        let token = renderToken
        render(next.text) { [weak self] pcm in
            self?.rendered(next, pcm: pcm, token: token)
        }
    }

    private func rendered(_ item: Announcement, pcm: Data?, token: Int) {
        guard token == renderToken, rendering != nil else { return }
        rendering = nil
        guard let pcm else {
            log("Speech synthesis failed: \(item.text)")
            pump()
            return
        }
        guard isValid(item) else {
            log("Dropped expired speech: \(item.text)")
            pump()
            return
        }
        guard let link, link.speechReady else {
            queue.pushFront(item)
            return
        }
        sequence = sequence % 0x3FFF + 1
        let id = SpeakerStream.clipID(sequence: sequence, kind: item.kind)
        sending = (item, id)
        texts[id] = item.text
        if texts.count > 64 {
            texts = texts.filter { entry in entry.key == id || onBoard.contains { $0.id == entry.key } }
        }
        link.sendClip(id: id, stream: SpeakerStream.encode(pcm, id: id, sampleRate: sampleRate))
    }

    // Route speech takes priority over a visual alert being synthesized or sent; resume the alert later if still valid.
    private func preemptVisual() {
        if let current = rendering, current.kind == .visual {
            renderToken += 1
            rendering = nil
            queue.push(current)
        }
        if let current = sending, current.item.kind == .visual, stop(current) {
            queue.push(current.item)
        }
    }

    // Stop sending the current sentence. Older firmware cannot truncate clips, so let the transfer finish.
    private func stop(_ current: (item: Announcement, id: UInt16)) -> Bool {
        guard let link, link.canAbortClips else { return false }
        switch link.abortClip(id: current.id) {
        case .partial(let sent):
            link.sendSpeechCommand(["t": "speech_cancel", "id": Int(current.id), "sent": sent], holdAudio: true)
        case .notQueued:
            link.sendSpeechCommand(["t": "speech_cancel", "ids": [Int(current.id)]], holdAudio: false)
        case .unsent:
            break
        }
        sending = nil
        return true
    }

    private func dropStale() {
        for item in queue.prune(keeping: isValid) {
            log("Dropped expired speech: \(item.text)")
        }
    }
}

// Schedules route speech and visual alerts for both the iPhone and ESP32.
// When navigation changes (route, destination, arrival, or end), remove invalid sentences from both outputs.
final class SpeechCenter {
    // Time limit, in seconds, for speaking a visual alert after its frame was received.
    static let visualTTL: TimeInterval = 3
    static let noticeTTL: TimeInterval = 30
    static let tripTTL: TimeInterval = 60

    var clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var phoneEnabled: () -> Bool = { true }
    var log: (String) -> Void = { _ in }

    let phone = PhoneVoice()
    let device = DeviceVoice()
    private(set) var announcer = RouteAnnouncer()
    var alerter = ObstacleAlerter()
    private(set) var emergency = false
    private var serial = 0

    init() {
        phone.isValid = { [unowned self] in self.isCurrent($0) }
        device.isValid = { [unowned self] in self.isCurrent($0) }
        phone.isInScope = { [unowned self] in self.announcer.isCurrent($0.scope) }
        device.isInScope = { [unowned self] in self.announcer.isCurrent($0.scope) }
        phone.log = { [unowned self] in self.log($0) }
        device.log = { [unowned self] in self.log($0) }
    }

    func isCurrent(_ item: Announcement) -> Bool {
        if let expires = item.expires, clock() >= expires { return false }
        return announcer.isCurrent(item.scope)
    }

    // Handle a navigation message (dest/nav) and return sentences to speak.
    @discardableResult
    func handle(_ message: [String: Any]) -> [String] {
        let before = announcer.navigatingTrip
        let phrases = announcer.handle(message)
        changed(from: before)
        for phrase in phrases { say(phrase.text, kind: .route, scope: phrase.scope) }
        return phrases.map(\.text)
    }

    @discardableResult
    func endNavigation() -> [String] {
        let before = announcer.navigatingTrip
        let phrases = announcer.end()
        changed(from: before)
        for phrase in phrases { say(phrase.text, kind: .route, scope: phrase.scope) }
        return phrases.map(\.text)
    }

    // Handle a YOLO frame; time is when the iPhone received it. Alert only during active navigation.
    @discardableResult
    func frame(_ sightings: [Sighting], capturedAt time: TimeInterval) -> String? {
        guard let trip = announcer.navigatingTrip,
              let text = alerter.update(sightings, at: time, now: clock()) else { return nil }
        say(text, kind: .visual, scope: .navigating(trip), expires: time + Self.visualTTL)
        return text
    }

    // Speak text in Test Mode.
    func sayTest(_ text: String) {
        say(text, kind: .route, scope: .always)
    }

    // Test Mode speaker test: only the ESP32 plays it, even when "Also play on iPhone" is on.
    func sayOnDeviceOnly(_ text: String) {
        say(text, kind: .route, scope: .always, onPhone: false)
    }

    // Handle speech and emergency messages from the ESP32.
    func board(_ message: [String: Any]) {
        switch message["t"] as? String {
        case "speech":
            guard let id = (message["id"] as? NSNumber)?.uint16Value, let state = message["state"] as? String else { return }
            device.boardEvent(id: id, state: state)
        case "emergency":
            let on = message["on"] as? Bool ?? false
            guard on != emergency else { return }
            emergency = on
            phone.hold(on)
            if !on { device.refresh() }
        default:
            break
        }
    }

    // Reset visual tracking on connect or disconnect because frames are no longer continuous after a disconnect.
    func linkChanged(ready: Bool) {
        alerter.reset()
        if ready {
            device.pump()
        } else {
            device.linkLost()
        }
    }

    private func changed(from trip: String?) {
        if announcer.navigatingTrip != trip { alerter.reset() }
        phone.refresh()
        device.refresh()
    }

    private func say(_ text: String, kind: SpeechKind, scope: SpeechScope, expires: TimeInterval? = nil, onPhone: Bool = true) {
        serial += 1
        let item = Announcement(
            serial: serial, text: text, kind: kind, scope: scope,
            expires: expires ?? defaultExpiry(scope)
        )
        log("Announcing: \(text)")
        if onPhone, phoneEnabled() { phone.enqueue(item) }
        device.enqueue(item)
    }

    private func defaultExpiry(_ scope: SpeechScope) -> TimeInterval? {
        switch scope {
        case .always, .waiting: return clock() + Self.noticeTTL
        case .trip: return clock() + Self.tripTTL
        case .navigating: return clock() + Self.visualTTL
        case .route, .step: return nil
        }
    }
}
