import Combine
import CoreLocation
import Foundation
import UIKit

final class Bridge: ObservableObject {

    static let shared = Bridge()

    struct LogEntry: Identifiable {
        let id = UUID()
        let text: String
    }

    static let serverURLKey = "serverURL"
    static let tokenKey = "deviceToken"

    static let locationSourceKey = "locationSource"

    static let swapColorBytesKey = "swapColorBytes"

    static let speakOnPhoneKey = "speakOnPhone"

    static let navigationModeKey = "navigationMode"
    static let googleKeyKey = "googleMapsKey"

    private static let statusText = [
        "ok": "正常",
        "arrived": "已到达",
        "no_destination": "还没有目的地",
        "waiting_for_gps": "等待 GPS",
        "place_not_found": "没找到这个地点",
        "route_not_found": "找不到路线",
        "not_understood": "没听清，请再说一次",
        "ended": "导航已结束",
    ]

    let ble = BLEManager()
    let location = LocationProvider()

    @Published private(set) var lastGPS = "—"
    @Published private(set) var heard = "—"
    @Published private(set) var destination = "—"
    @Published private(set) var instruction = "—"
    @Published private(set) var cloudStatus = "还没有连接"
    @Published private(set) var log: [LogEntry] = []

    @Published private(set) var cameraImage: UIImage?
    @Published private(set) var obstacles: [Obstacle] = []
    @Published private(set) var cameraStatus = "还没有收到 ESP32 的视频"

    enum Mode: String, Hashable {
        case real, test
    }

    @Published private(set) var mode: Mode?

    // 「说目的地」按钮：nil 表示可以按，否则是按钮上显示的进度
    @Published private(set) var recordingStatus: String?
    private var recordingToken = 0

    private var framer = LineFramer()
    private var audio = AudioCollector()
    private var video = VideoFramer()
    private var framesReceived = 0
    private var busyDrops = 0
    private var frameTimes: [Date] = []
    private var lastDetectMilliseconds: Double?
    private let speech = SpeechEngine()

    private let voice = SpeechCenter()
    private let localNav = LocalNavigator {
        GoogleMapsClient(
            apiKey: (UserDefaults.standard.string(forKey: Bridge.googleKeyKey) ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }
    private let transcriber: Transcriber = AppleTranscriber()
    private let detector = ObstacleDetector()
    private var detecting = false
    private var lastObstacleSummary: String?
    private var gpsInFlight = false
    private var lastGPSUpload = Date.distantPast
    private var lastNavStatus = ""
    private var loggedIgnoredGPS = false
    private var lastRejectedFix: FixCheck?

    private let gpsInterval: TimeInterval = 2

    var usesPhoneNavigation: Bool {
        (UserDefaults.standard.string(forKey: Self.navigationModeKey) ?? "phone") == "phone"
    }

    private var usesPhoneGPS: Bool {
        (UserDefaults.standard.string(forKey: Self.locationSourceKey) ?? "phone") == "phone"
    }

    private var cloud: CloudClient {
        let defaults = UserDefaults.standard
        return CloudClient(
            baseURL: defaults.string(forKey: Self.serverURLKey) ?? "",
            token: defaults.string(forKey: Self.tokenKey) ?? ""
        )
    }

    private init() {
        ble.onTX = { [weak self] chunk in self?.receiveTX(chunk) }
        ble.onAudio = { [weak self] chunk in self?.receiveAudio(chunk) }
        ble.onVideo = { [weak self] packet in self?.receiveVideo(packet) }
        ble.onClipSent = { [weak self] id in self?.voice.device.clipSent(id) }
        ble.clipMayFinish = { [weak self] id in self?.voice.device.mayFinish(id) ?? true }
        ble.onDisconnect = { [weak self] reason in self?.addLog("ESP32 断开原因：\(reason)") }
        ble.onReadyChange = { [weak self] ready in
            guard let self else { return }
            self.addLog(ready ? "ESP32 已连接" : "ESP32 已断开")
            self.setRecording(nil)

            self.video.reset()
            self.frameTimes.removeAll()
            if ready {
                self.framer.reset()
                if !self.ble.hasSpeaker { self.addLog("ESP32 固件没有扬声器特征，语音只在 iPhone 上播放") }

                self.sendToDevice(["t": "hello", "v": 2])
            }
            self.voice.linkChanged(ready: ready)
        }
        setUpVoice()
        location.onLocation = { [weak self] fix in self?.receivePhoneLocation(fix) }
        if usesPhoneGPS {
            location.start()
        }
    }

    private func setUpVoice() {
        voice.log = { [weak self] in self?.addLog($0) }
        voice.phoneEnabled = { UserDefaults.standard.object(forKey: Bridge.speakOnPhoneKey) as? Bool ?? true }
        voice.phone.start = { [weak self] item, token in self?.speech.speakOnPhone(item.text, token: token) }
        voice.phone.stop = { [weak self] in self?.speech.stopPhone() }
        speech.onPhoneDone = { [weak self] token in self?.voice.phone.finished(token: token) }
        voice.device.link = ble
        voice.device.sampleRate = Int(SpeechEngine.sampleRate)
        voice.device.render = { [weak self] text, done in
            guard let self else { return }
            Task { done(await self.speech.pcm(for: text)) }
        }
    }

    func setLocationSource(phone: Bool) {
        UserDefaults.standard.set(phone ? "phone" : "esp32", forKey: Self.locationSourceKey)
        loggedIgnoredGPS = false
        if phone {
            location.start()
            addLog("位置来源：iPhone GPS")
        } else {
            location.stop()
            addLog("位置来源：ESP32 GPS")
        }
    }

    private func receivePhoneLocation(_ fix: CLLocation) {
        let message: [String: Any] = [
            "t": "gps",
            "lat": (fix.coordinate.latitude * 1e6).rounded() / 1e6,
            "lng": (fix.coordinate.longitude * 1e6).rounded() / 1e6,
            "acc": Int(fix.horizontalAccuracy.rounded()),
            "src": LocationProvider.isSimulator
                ? "simulator"
                : (LocationProvider.isSimulated(fix) ? "simulated" : "phone"),
        ]
        handleGPS(message, line: DeviceMessage.encode(message).dropLast())
    }

    // MARK: - 来自 ESP32 的数据

    private func receiveTX(_ chunk: Data) {
        for line in framer.append(chunk) {
            handleLine(line)
        }
    }

    private func receiveAudio(_ chunk: Data) {
        audio.append(chunk)
    }

    private func handleLine(_ line: Data) {
        guard let message = DeviceMessage.decode(line), let kind = message["t"] as? String else {
            addLog("收到看不懂的消息：\(String(decoding: line.prefix(60), as: UTF8.self))")
            return
        }
        switch kind {
        case "gps":
            if usesPhoneGPS {
                if !loggedIgnoredGPS {
                    loggedIgnoredGPS = true
                    addLog("正在使用 iPhone GPS，忽略 ESP32 发来的位置")
                }
            } else {
                handleGPS(message, line: line)
            }
        case "audio_start":
            audio.start(message)
            addLog("正在接收录音…")
            setRecording("正在接收录音…", timeout: Self.recordingTimeout, timeoutLog: "录音没有收完")
        case "audio_end":
            setRecording(nil)
            finishAudio()
        case "record":
            handleRecordReply(message)
        case "hello":

            let version = (message["v"] as? NSNumber)?.intValue ?? 1
            ble.speechProtocol = version
            addLog("ESP32 固件语音协议 v\(version)")
        case "speech":
            logSpeechEvent(message)
            voice.board(message)
        case "emergency":
            let on = message["on"] as? Bool ?? false
            addLog(on ? "ESP32 紧急告警：普通语音暂停" : "ESP32 紧急告警解除")
            voice.board(message)
        default:
            // 其他消息（例如超声波）：云端模式原样转发；本机模式先不处理
            if !usesPhoneNavigation {
                relay { try await $0.sendMessage(line) }
            }
        }
    }

    private func handleGPS(_ message: [String: Any], line: Data) {
        guard let lat = (message["lat"] as? NSNumber)?.doubleValue,
              let lng = ((message["lng"] ?? message["lon"]) as? NSNumber)?.doubleValue else { return }
        let accuracy = (message["acc"] as? NSNumber)?.doubleValue
        // iPhone 的定位在 LocationProvider 里已经查过；ESP32 的在这里查（坐标、精度）
        let check = FixFilter.check(lat: lat, lng: lng, accuracy: accuracy, age: nil)
        guard check == .ok else {
            if check != lastRejectedFix {
                lastRejectedFix = check
                addLog("GPS \(check.reason)，不用：\(lat), \(lng)")
            }
            return
        }
        lastRejectedFix = nil
        lastGPS = String(format: "%.6f, %.6f", lat, lng)
        guard !gpsInFlight, Date().timeIntervalSince(lastGPSUpload) >= gpsInterval else { return }
        gpsInFlight = true
        lastGPSUpload = Date()
        let done: () -> Void = { [weak self] in self?.gpsInFlight = false }
        if usesPhoneNavigation {
            navigateLocally({ try await $0.updateLocation(LatLng(lat: lat, lng: lng), accuracy: accuracy) }, done: done)
        } else {
            relay({ try await $0.sendMessage(line) }, done: done)
        }
    }

    // VIDEO 特征收到的一包：拼满一帧就交给 YOLO
    private func receiveVideo(_ packet: Data) {
        let droppedBefore = video.dropped
        let frame = video.append(packet)
        if video.dropped != droppedBefore { updateVideoStatus() }
        if let frame { handleFrame(frame) }
    }

    private func handleFrame(_ frame: VideoFramer.Frame) {
        // 视觉提醒按画面收齐的时间算新旧
        let completedAt = ProcessInfo.processInfo.systemUptime
        framesReceived += 1
        frameTimes.append(Date())
        if frameTimes.count > 6 { frameTimes.removeFirst(frameTimes.count - 6) }
        let bigEndian = !UserDefaults.standard.bool(forKey: Self.swapColorBytesKey)
        guard let cgImage = RGB565.image(
            frame.pixels, width: VideoFramer.width, height: VideoFramer.height, bigEndian: bigEndian
        ) else {
            addLog("视频帧 \(frame.id) 转换失败")
            return
        }
        // 上一帧还在识别就跳过这一帧，避免越积越多
        guard !detecting else {
            busyDrops += 1
            updateVideoStatus()
            return
        }
        detecting = true
        Task {
            defer { detecting = false }
            do {
                let result = try await detector.detect(cgImage)
                cameraImage = UIImage(cgImage: cgImage)
                obstacles = result.obstacles
                lastDetectMilliseconds = result.milliseconds
                updateVideoStatus()
                sendToDevice(Self.obstacleMessage(result.obstacles))
                voice.frame(result.obstacles.map { Sighting(label: $0.label, box: $0.box) }, capturedAt: completedAt)
                let summary = result.obstacles.prefix(3).map { "\($0.name)（\($0.positionName)）" }
                    .joined(separator: "、")
                if summary != lastObstacleSummary {
                    lastObstacleSummary = summary
                    addLog("障碍物：\(summary.isEmpty ? "没有" : summary)")
                }
            } catch {
                cameraStatus = "识别失败：\(error.localizedDescription)"
                addLog(cameraStatus)
            }
        }
    }

    private func updateVideoStatus() {
        var parts = ["\(VideoFramer.width)×\(VideoFramer.height)"]
        if let first = frameTimes.first, let last = frameTimes.last, frameTimes.count > 1 {
            let fps = Double(frameTimes.count - 1) / max(last.timeIntervalSince(first), 0.001)
            parts.append(String(format: "%.1f 帧/秒", fps))
        }
        parts.append("已收 \(framesReceived) 帧")
        if video.dropped > 0 { parts.append("缺包丢弃 \(video.dropped)") }
        if busyDrops > 0 { parts.append("识别忙跳过 \(busyDrops)") }
        if let lastDetectMilliseconds { parts.append(String(format: "识别 %.0f 毫秒", lastDetectMilliseconds)) }
        cameraStatus = parts.joined(separator: " · ")
    }

    // 发给 ESP32 的障碍物消息：最多 3 个，按框的大小（远近）排序。
    // area、conf 用整数百分比，避免小数在 JSON 里变成 0.95999999999999996
    static func obstacleMessage(_ obstacles: [Obstacle]) -> [String: Any] {
        let items: [[String: Any]] = obstacles.prefix(3).map {
            [
                "name": $0.name,
                "label": $0.label,
                "pos": $0.position,
                "area": Int(($0.area * 100).rounded()),
                "conf": Int((Double($0.confidence) * 100).rounded()),
            ]
        }
        return ["t": "obstacles", "items": items]
    }

    private func finishAudio() {
        guard let clip = audio.finish() else { return }
        logLevel(clip)
        saveLastRecording(clip.wav)
        if let expected = clip.expectedBytes, expected != clip.receivedBytes {
            addLog("录音不完整：收到 \(clip.receivedBytes) / \(expected) 字节")
        }
        if usesPhoneNavigation {
            addLog(String(format: "录音 %.1f 秒，正在 iPhone 上识别…", clip.seconds))
            let transcriber = self.transcriber
            navigateLocally { [weak self] navigator in
                try await navigator.setDestination(recording: clip.wav, transcriber: transcriber) { error in
                    self?.addLog("识别失败：\(error.localizedDescription)")
                }
            }
        } else {
            addLog(String(format: "录音 %.1f 秒，正在上传识别…", clip.seconds))
            relay { try await $0.sendAudio(wav: clip.wav) }
        }
    }

    private func logLevel(_ clip: AudioCollector.Clip) {
        var text = String(format: "录音音量：最大 %.1f%%，平均 %.2f%%", clip.peak * 100, clip.rms * 100)
        if clip.peak == 0 {
            text += "。全是 0：麦克风没有声音，检查 nav_main.py 的 MIC_CHANNEL（left / right）和接线"
        } else if clip.peak < 0.02 {
            text += "。声音太小，识别器可能听不出来"
        }
        addLog(text)
    }

    // 最后一段录音存成 Documents/last_recording.wav，可以用 Xcode 或 devicectl 拷到电脑上听
    private func saveLastRecording(_ wav: Data) {
        guard let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        try? wav.write(to: folder.appendingPathComponent("last_recording.wav"))
    }

    // MARK: - 来自界面的操作

    /// 进入真实模式 / 测试模式
    func enter(_ newMode: Mode) {
        mode = newMode
        switch newMode {
        case .real:
            // 真实模式：只用 iPhone 的真实 GPS
            location.allowSimulated = false
            if usesPhoneGPS {
                location.start()
            } else {
                setLocationSource(phone: true)
            }
            addLog("进入真实模式：只用真的 ESP32 和真实 GPS")
        case .test:
            location.allowSimulated = true
            addLog("进入测试模式")
        }
    }

    /// 回到首页
    func leaveMode() {
        mode = nil
    }

    /// 结束导航：清掉路线，已经排队或正在发的旧语音都撤下
    func endNavigation() {
        addLog("结束导航")
        voice.endNavigation()
        instruction = Self.statusText["ended"] ?? "导航已结束"
        lastNavStatus = "ended"
        if usesPhoneNavigation {
            localNav.endNavigation()
            sendToDevice(["t": "nav", "status": "ended"])
        } else {
            relay { try await $0.sendMessage(DeviceMessage.encode(["t": "nav_end"])) }
        }
    }

    /// 「说目的地」：请 ESP32 录音，和按 ESP32 上的录音键一样，录完发回来识别
    func requestRecording() {
        guard ble.isReady, recordingStatus == nil else { return }
        sendToDevice(["t": "record"])
        addLog("已请 ESP32 开始录音")
        setRecording("等待 ESP32…", timeout: 3,
                     timeoutLog: "ESP32 没有回应：可能正在录音，或者固件还不支持 App 录音（要更新 navaid/ble.py 和 nav_main.py）")
    }

    // 录音 5 秒，再用约 10 秒传完
    private static let recordingTimeout: TimeInterval = 40

    private func handleRecordReply(_ message: [String: Any]) {
        switch message["state"] as? String {
        case "start":
            let seconds = (message["seconds"] as? NSNumber)?.intValue ?? 5
            addLog("ESP32 开始录音 \(seconds) 秒，请说出目的地")
            setRecording("正在录音…", timeout: Self.recordingTimeout, timeoutLog: "没有收到 ESP32 的录音")
        case "busy":
            addLog("ESP32 正在紧急告警，现在不能录音，请稍后再试")
            setRecording(nil)
        default:
            break
        }
    }

    // 超时还停在这一步：恢复按钮，写一条日志
    private func setRecording(_ status: String?, timeout: TimeInterval = 0, timeoutLog: String = "") {
        recordingToken += 1
        recordingStatus = status
        guard status != nil, timeout > 0 else { return }
        let token = recordingToken
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard let self, self.recordingToken == token else { return }
            self.recordingStatus = nil
            self.addLog(timeoutLog)
        }
    }

    /// 不用 ESP32 录音，直接输入目的地（测试用）
    func sendTestDestination(_ text: String) {
        guard mode != .real else { return }
        let line = DeviceMessage.encode(["t": "dest_text", "text": text])
        addLog("测试目的地：\(text)")
        if usesPhoneNavigation {
            navigateLocally { try await $0.setDestination(heard: text) }
        } else {
            relay { try await $0.sendMessage(line) }
        }
    }

    func checkCloud() {
        if usesPhoneNavigation {
            let key = UserDefaults.standard.string(forKey: Self.googleKeyKey) ?? ""
            cloudStatus = key.trimmingCharacters(in: .whitespaces).isEmpty
                ? "还没填 Google API 密钥（设置里填写）" : "本机导航（Google）"
            return
        }
        Task {
            do {
                cloudStatus = try await cloud.health()
            } catch {
                cloudStatus = "连不上：\(error.localizedDescription)"
            }
        }
    }

    /// iPhone 摄像头识别的结果也发给 ESP32
    func sendObstaclesToDevice(_ obstacles: [Obstacle]) {
        sendToDevice(Self.obstacleMessage(obstacles))
    }

    // MARK: - 转发

    /// 调用云端，把回复逐条发给 ESP32
    private func relay(
        _ call: @escaping (CloudClient) async throws -> [[String: Any]],
        done: (() -> Void)? = nil
    ) {
        let client = cloud
        deliver({ try await call(client) }, failure: "云端请求失败", okStatus: "正常", done: done)
    }

    /// 本机导航：iPhone 直接调用 Google，回复和云端的一样
    private func navigateLocally(
        _ call: @escaping (LocalNavigator) async throws -> [[String: Any]],
        done: (() -> Void)? = nil
    ) {
        let navigator = localNav
        deliver({ try await call(navigator) }, failure: "Google 请求失败", okStatus: "本机导航（Google）", done: done)
    }

    private func deliver(
        _ call: @escaping () async throws -> [[String: Any]],
        failure: String,
        okStatus: String,
        done: (() -> Void)?
    ) {
        Task {
            defer { done?() }
            do {
                let replies = try await call()
                cloudStatus = okStatus
                for reply in replies {
                    show(reply)
                    sendToDevice(reply)
                }
            } catch {
                cloudStatus = "出错"
                addLog("\(failure)：\(error.localizedDescription)")
                // 告诉 ESP32 网络有问题（固件可以用蜂鸣器提示）
                sendToDevice(["t": "error", "msg": "cloud"])
            }
        }
    }

    // MARK: - 路线语音

    /// 测试模式的「朗读」
    func speak(_ text: String) {
        voice.sayTest(text)
    }

    private func logSpeechEvent(_ message: [String: Any]) {
        guard let id = (message["id"] as? NSNumber)?.uint16Value, let state = message["state"] as? String else { return }
        let text = voice.device.text(for: id) ?? "#\(id)"
        switch state {
        case "play": addLog("ESP32 开始播放：\(text)")
        case "drop": addLog("ESP32 丢弃：\(text)")
        default: break
        }
    }

    private func sendToDevice(_ message: [String: Any]) {
        // 没连上 ESP32 时 send 什么都不做
        ble.send(DeviceMessage.encode(message))
    }

    /// 在界面上显示云端回复
    private func show(_ reply: [String: Any]) {
        let status = reply["status"] as? String ?? ""
        let statusText = Self.statusText[status] ?? status
        switch reply["t"] as? String {
        case "heard":
            heard = reply["text"] as? String ?? ""
            addLog("听到：\(heard)")
        case "dest":
            destination = status == "ok" ? (reply["name"] as? String ?? "") : statusText
            addLog("目的地：\(destination)")
        case "nav":
            switch status {
            case "ok":
                let now = reply["now"] as? String ?? ""
                let next = reply["next"] as? String ?? ""
                let meters = reply["in_m"] as? Int ?? 0
                instruction = "\(now)；\(meters) 米后：\(next)"
                // Google 的提示，例如 "走楼梯"
                if let note = reply["note"] as? String { instruction += "\n现在：\(note)" }
                if let nextNote = reply["next_note"] as? String { instruction += "\n下一步：\(nextNote)" }
            case "arrived":
                instruction = "已到达 \(reply["name"] as? String ?? "")"
            case "ended":
                instruction = statusText
                destination = "—"
            default:
                instruction = statusText
            }
            if status != lastNavStatus {
                lastNavStatus = status
                addLog("导航：\(statusText)")
            }
        default:
            break
        }
        voice.handle(reply)
    }

    func addLog(_ text: String) {
        let time = Date().formatted(date: .omitted, time: .standard)
        log.append(LogEntry(text: "\(time)  \(text)"))
        if log.count > 50 { log.removeFirst(log.count - 50) }
        print("[NavAid] \(text)")  // Xcode 控制台里也能看到
    }
}
