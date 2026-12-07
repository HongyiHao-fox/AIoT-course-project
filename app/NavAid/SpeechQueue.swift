import Foundation

// 两类播报：路线（转弯、到达、出错提示、测试朗读）优先于视觉提醒（YOLO）
enum SpeechKind: UInt16 {
    case route = 0
    case visual = 1
}

// 一句话在什么导航状态下还有用，判断见 RouteAnnouncer.isCurrent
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

// 路线语音排在所有视觉提醒前面；同类先来先说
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
        // 积压太多：先丢最旧的视觉提醒
        while items.count > Self.limit {
            items.remove(at: items.firstIndex(where: { $0.kind == .visual }) ?? 0)
        }
    }

    // 被打断、仍然有效的一句放回同类的最前面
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

    // 去掉 keep 返回 false 的，返回被去掉的
    mutating func prune(keeping keep: (Announcement) -> Bool) -> [Announcement] {
        let removed = items.filter { !keep($0) }
        if !removed.isEmpty { items.removeAll { !keep($0) } }
        return removed
    }

    mutating func removeAll() {
        items.removeAll()
    }
}

// iPhone 自己说：一次一句。过期的不开口；已经开口的只在导航状态变了（换路线、换目的地、结束）时停，
// 时间上到期的让它说完，免得半句被掐断
final class PhoneVoice {
    var isValid: (Announcement) -> Bool = { _ in true }
    var isInScope: (Announcement) -> Bool = { _ in true }
    // 第二个参数是这次开口的编号，说完或被停下时用 finished(token:) 报回来
    var start: (Announcement, Int) -> Void = { _, _ in }
    var stop: () -> Void = {}
    var log: (String) -> Void = { _ in }

    private(set) var queue = AnnouncementQueue()
    private(set) var speaking: Announcement?
    private(set) var held = false
    private var token = 0

    func enqueue(_ item: Announcement) {
        queue.push(item)
        // 路线语音来了：正在说的视觉提醒先停下，之后（如果还有效）再说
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

    // 一句说完或被停下。编号对不上的是之前停下的那一次（同一句重说时编号不同）
    func finished(token: Int) {
        guard speaking != nil, token == self.token else { return }
        speaking = nil
        next()
    }

    // ESP32 紧急告警时 iPhone 也停下；被打断的路线语音之后重说，视觉提醒不补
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

// 发语音给 ESP32 的蓝牙连接（App 里是 BLEManager，测试里是假的）
protocol SpeakerLink: AnyObject {
    var speechReady: Bool { get }
    // 固件回过 hello v2：支持 speech_cancel 和播放事件
    var canAbortClips: Bool { get }
    func sendClip(id: UInt16, stream: Data)
    func abortClip(id: UInt16) -> ClipAbort
    // holdAudio：这条 RX 消息被确认之前不再发语音数据，保证 ESP32 先知道在哪里截断
    func sendSpeechCommand(_ message: [String: Any], holdAudio: Bool)
}

// ESP32 扬声器的发送队列：一次合成、发送一句。
// 句子过期了就丢掉；正在发的停发并告诉 ESP32 在哪里截断；已经发完的让 ESP32 取消
final class DeviceVoice {
    static let boardMemory = 8

    weak var link: SpeakerLink?
    var isValid: (Announcement) -> Bool = { _ in true }
    // 已经交给 ESP32 的句子只看导航状态还对不对：时间上到期的视觉提醒由 ESP32 按等待时间丢掉，
    // 已经开始播的让它播完
    var isInScope: (Announcement) -> Bool = { _ in true }
    var render: (String, @escaping (Data?) -> Void) -> Void = { _, done in done(nil) }
    var log: (String) -> Void = { _ in }
    var sampleRate = 8000

    private(set) var queue = AnnouncementQueue()
    private var rendering: Announcement?
    private var renderToken = 0
    private var sending: (item: Announcement, id: UInt16)?
    // 已经发完、ESP32 还没报告播完的（只有新固件才记）
    private var onBoard: [(id: UInt16, item: Announcement)] = []
    private var sequence: UInt16 = 0
    private var texts: [UInt16: String] = [:]

    var isIdle: Bool { rendering == nil && sending == nil && queue.isEmpty }

    func text(for id: UInt16) -> String? {
        texts[id]
    }

    func enqueue(_ item: Announcement) {
        queue.push(item)
        if item.kind == .route { preemptVisual() }
        pump()
    }

    // 导航状态变了：丢掉、停发、取消已经无效的句子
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

    // 这一句的最后一包发出去之前：已经过期就停发。ESP32 收不全这一句，按截断位置丢掉，不会播出半句
    func mayFinish(_ id: UInt16) -> Bool {
        guard let current = sending, current.id == id, !isValid(current.item) else { return true }
        guard stop(current) else { return true }  // 旧固件不能截断，只好发完
        log("Stopped sending expired speech: \(current.item.text)")
        pump()
        return false
    }

    // 蓝牙把这一句的最后一包交出去了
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

    // ESP32 报告某一句播完或丢弃了
    func boardEvent(id: UInt16, state: String) {
        if state == "done" || state == "drop" {
            onBoard.removeAll { $0.id == id }
        }
    }

    // 断线：ESP32 会丢掉这个连接收到的所有语音。没发完或没播完、仍然有效的路线语音，重连后重发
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

    // 路线语音来了：正在合成或发送的视觉提醒让路，之后（如果还有效）再说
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

    // 停发正在发送的一句。旧固件不能中途截断，只好让它发完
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

// 路线播报和视觉提醒的总调度：一句话同时交给 iPhone 和 ESP32 两个出口；
// 导航状态一变（换路线、换目的地、到达、结束），两边已经没用的句子都撤下
final class SpeechCenter {
    // 视觉提醒从画面收齐算起，多久没说出来就不说了（秒）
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

    // 导航消息（dest / nav），本机导航和云端导航一样。返回要说的句子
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

    // YOLO 处理完一帧；time 是这一帧在 iPhone 上收齐的时间。只在导航进行中提醒
    @discardableResult
    func frame(_ sightings: [Sighting], capturedAt time: TimeInterval) -> String? {
        guard let trip = announcer.navigatingTrip,
              let text = alerter.update(sightings, at: time, now: clock()) else { return nil }
        say(text, kind: .visual, scope: .navigating(trip), expires: time + Self.visualTTL)
        return text
    }

    // 测试模式的「朗读」
    func sayTest(_ text: String) {
        say(text, kind: .route, scope: .always)
    }

    // ESP32 发来的 speech、emergency 消息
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

    // 蓝牙连上或断开：断开时画面不再连续，视觉跟踪重来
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

    private func say(_ text: String, kind: SpeechKind, scope: SpeechScope, expires: TimeInterval? = nil) {
        serial += 1
        let item = Announcement(
            serial: serial, text: text, kind: kind, scope: scope,
            expires: expires ?? defaultExpiry(scope)
        )
        log("Announcing: \(text)")
        if phoneEnabled() { phone.enqueue(item) }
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
