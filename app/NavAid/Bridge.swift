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
        "ok": "OK",
        "arrived": "Arrived",
        "no_destination": "No destination yet",
        "waiting_for_gps": "Waiting for GPS",
        "place_not_found": "Couldn't find that place",
        "route_not_found": "Couldn't find a route",
        "not_understood": "Didn't catch that, please say it again",
        "ended": "Navigation ended",
    ]

    let ble = BLEManager()
    let location = LocationProvider()

    @Published private(set) var lastGPS = "—"
    @Published private(set) var heard = "—"
    @Published private(set) var destination = "—"
    @Published private(set) var instruction = "—"
    @Published private(set) var cloudStatus = "Not connected yet"
    @Published private(set) var log: [LogEntry] = []

    @Published private(set) var cameraImage: UIImage?
    @Published private(set) var obstacles: [Obstacle] = []
    @Published private(set) var cameraStatus = "No video received from the ESP32 yet"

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
        ble.onDisconnect = { [weak self] reason in self?.addLog("ESP32 disconnect reason: \(reason)") }
        ble.onReadyChange = { [weak self] ready in
            guard let self else { return }
            self.addLog(ready ? "ESP32 connected" : "ESP32 disconnected")
            self.setRecording(nil)

            self.video.reset()
            self.frameTimes.removeAll()
            if ready {
                self.framer.reset()
                if !self.ble.hasSpeaker { self.addLog("ESP32 firmware has no speaker characteristic; speech plays only on the iPhone") }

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
            addLog("Location source: iPhone GPS")
        } else {
            location.stop()
            addLog("Location source: ESP32 GPS")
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
            addLog("Received a message that couldn't be parsed: \(String(decoding: line.prefix(60), as: UTF8.self))")
            return
        }
        switch kind {
        case "gps":
            if usesPhoneGPS {
                if !loggedIgnoredGPS {
                    loggedIgnoredGPS = true
                    addLog("Using iPhone GPS; ignoring the location sent by the ESP32")
                }
            } else {
                handleGPS(message, line: line)
            }
        case "audio_start":
            audio.start(message)
            addLog("Receiving recording…")
            setRecording("Receiving recording…", timeout: Self.recordingTimeout, timeoutLog: "Recording was not fully received")
        case "audio_end":
            setRecording(nil)
            finishAudio()
        case "record":
            handleRecordReply(message)
        case "hello":

            let version = (message["v"] as? NSNumber)?.intValue ?? 1
            ble.speechProtocol = version
            addLog("ESP32 firmware voice protocol v\(version)")
        case "speech":
            logSpeechEvent(message)
            voice.board(message)
        case "emergency":
            let on = message["on"] as? Bool ?? false
            addLog(on ? "ESP32 emergency alert: normal speech paused" : "ESP32 emergency alert cleared")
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
                addLog("GPS \(check.reason), not used: \(lat), \(lng)")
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
            addLog("Failed to convert video frame \(frame.id)")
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
                let summary = result.obstacles.prefix(3).map {                 "\($0.name) (\($0.positionName))" }
                    .joined(separator: ", ")
                if summary != lastObstacleSummary {
                    lastObstacleSummary = summary
                    addLog("Obstacles: \(summary.isEmpty ? "none" : summary)")
                }
            } catch {
                cameraStatus = "Detection failed: \(error.localizedDescription)"
                addLog(cameraStatus)
            }
        }
    }

    private func updateVideoStatus() {
        var parts = ["\(VideoFramer.width)×\(VideoFramer.height)"]
        if let first = frameTimes.first, let last = frameTimes.last, frameTimes.count > 1 {
            let fps = Double(frameTimes.count - 1) / max(last.timeIntervalSince(first), 0.001)
            parts.append(String(format: "%.1f fps", fps))
        }
        parts.append("\(framesReceived) frames received")
        if video.dropped > 0 { parts.append("dropped (missing packets) \(video.dropped)") }
        if busyDrops > 0 { parts.append("skipped (detector busy) \(busyDrops)") }
        if let lastDetectMilliseconds { parts.append(String(format: "detection %.0f ms", lastDetectMilliseconds)) }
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
            addLog("Incomplete recording: received \(clip.receivedBytes) / \(expected) bytes")
        }
        if usesPhoneNavigation {
            addLog(String(format: "Recorded %.1f s, recognizing on the iPhone…", clip.seconds))
            let transcriber = self.transcriber
            navigateLocally { [weak self] navigator in
                try await navigator.setDestination(recording: clip.wav, transcriber: transcriber) { error in
                    self?.addLog("Recognition failed: \(error.localizedDescription)")
                }
            }
        } else {
            addLog(String(format: "Recorded %.1f s, uploading for recognition…", clip.seconds))
            relay { try await $0.sendAudio(wav: clip.wav) }
        }
    }

    private func logLevel(_ clip: AudioCollector.Clip) {
        var text = String(format: "Recording level: peak %.1f%%, average %.2f%%", clip.peak * 100, clip.rms * 100)
        if clip.peak == 0 {
            text += ". All zeros: the microphone picked up no sound. Check MIC_CHANNEL (left / right) in nav_main.py and the wiring"
        } else if clip.peak < 0.02 {
            text += ". Too quiet; the recognizer may not be able to hear it"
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
            addLog("Entered Real Mode: using only the real ESP32 and real GPS")
        case .test:
            location.allowSimulated = true
            addLog("Entered Test Mode")
        }
    }

    /// 回到首页
    func leaveMode() {
        mode = nil
    }

    /// 结束导航：清掉路线，已经排队或正在发的旧语音都撤下
    func endNavigation() {
        addLog("Navigation ended")
        voice.endNavigation()
        instruction = Self.statusText["ended"] ?? "Navigation ended"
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
        addLog("Asked the ESP32 to start recording")
        setRecording("Waiting for ESP32…", timeout: 3,
                     timeoutLog: "No response from the ESP32: it may already be recording, or the firmware doesn't support app recording yet (update navaid/ble.py and nav_main.py)")
    }

    // 录音 5 秒，再用约 10 秒传完
    private static let recordingTimeout: TimeInterval = 40

    private func handleRecordReply(_ message: [String: Any]) {
        switch message["state"] as? String {
        case "start":
            let seconds = (message["seconds"] as? NSNumber)?.intValue ?? 5
            addLog("ESP32 started recording for \(seconds) s. Say your destination")
            setRecording("Recording…", timeout: Self.recordingTimeout, timeoutLog: "No recording received from the ESP32")
        case "busy":
            addLog("The ESP32 is sounding an emergency alert and can't record right now. Try again shortly")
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
        addLog("Test destination: \(text)")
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
                ? "Google API key not set (enter it in Settings)" : "Local navigation (Google)"
            return
        }
        Task {
            do {
                cloudStatus = try await cloud.health()
            } catch {
                cloudStatus = "Can't connect: \(error.localizedDescription)"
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
        deliver({ try await call(client) }, failure: "Cloud request failed", okStatus: "OK", done: done)
    }

    /// 本机导航：iPhone 直接调用 Google，回复和云端的一样
    private func navigateLocally(
        _ call: @escaping (LocalNavigator) async throws -> [[String: Any]],
        done: (() -> Void)? = nil
    ) {
        let navigator = localNav
        deliver({ try await call(navigator) }, failure: "Google request failed", okStatus: "Local navigation (Google)", done: done)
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
                cloudStatus = "Error"
                addLog("\(failure): \(error.localizedDescription)")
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
        case "play": addLog("ESP32 started playing: \(text)")
        case "drop": addLog("ESP32 dropped: \(text)")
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
            addLog("Heard: \(heard)")
        case "dest":
            destination = status == "ok" ? (reply["name"] as? String ?? "") : statusText
            addLog("Destination: \(destination)")
        case "nav":
            switch status {
            case "ok":
                let now = reply["now"] as? String ?? ""
                let next = reply["next"] as? String ?? ""
                let meters = reply["in_m"] as? Int ?? 0
                instruction = "\(now); in \(meters) m: \(next)"
                // Google's hints, e.g. "Take the stairs"
                if let note = reply["note"] as? String { instruction += "\nNow: \(note)" }
                if let nextNote = reply["next_note"] as? String { instruction += "\nNext: \(nextNote)" }
            case "arrived":
                instruction = "Arrived at \(reply["name"] as? String ?? "")"
            case "ended":
                instruction = statusText
                destination = "—"
            default:
                instruction = statusText
            }
            if status != lastNavStatus {
                lastNavStatus = status
                addLog("Navigation: \(statusText)")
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
