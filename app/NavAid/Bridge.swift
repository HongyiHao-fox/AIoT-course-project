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


    static let swapColorBytesKey = "swapColorBytes"

    static let speakOnPhoneKey = "speakOnPhone"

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
    @Published private(set) var navStatus = "Not checked yet"
    @Published private(set) var log: [LogEntry] = []

    @Published private(set) var cameraImage: UIImage?
    @Published private(set) var obstacles: [Obstacle] = []
    @Published private(set) var cameraStatus = "No video received from the ESP32 yet"

    // The app starts in Real Mode; Test Mode is only reachable from Settings.
    enum Mode {
        case real, test
    }

    @Published private(set) var mode = Mode.real

    // Say Destination button state; nil means enabled, otherwise show the recording progress.
    @Published private(set) var recordingStatus: String?
    // Real Mode uses these recording stages to provide haptic feedback.
    static let recordingWaiting = "Waiting for ESP32…"
    static let recordingActive = "Recording…"
    static let recordingReceiving = "Receiving recording…"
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
    private let detector = ObstacleDetector.shared
    private var detecting = false
    private var lastObstacleSummary: String?
    private var gpsInFlight = false
    private var lastGPSUpdate = Date.distantPast
    private var lastNavStatus = ""

    private let gpsInterval: TimeInterval = 2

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
        location.start()
        addLog("Real Mode: using only the real ESP32 and real GPS")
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

    // LocationProvider has validated coordinates, accuracy, age, and simulation; forward fixes to navigation at most every 2 seconds.
    private func receivePhoneLocation(_ fix: CLLocation) {
        let point = LatLng(lat: fix.coordinate.latitude, lng: fix.coordinate.longitude)
        let accuracy = fix.horizontalAccuracy
        lastGPS = String(format: "%.6f, %.6f", point.lat, point.lng)
        guard !gpsInFlight, Date().timeIntervalSince(lastGPSUpdate) >= gpsInterval else { return }
        gpsInFlight = true
        lastGPSUpdate = Date()
        navigateLocally({ try await $0.updateLocation(point, accuracy: accuracy) }) { [weak self] in
            self?.gpsInFlight = false
        }
    }

    // MARK: - Data from the ESP32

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
        case "audio_start":
            audio.start(message)
            addLog("Receiving recording…")
            setRecording(Self.recordingReceiving, timeout: Self.recordingTimeout, timeoutLog: "Recording was not fully received")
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
            // Other messages (such as ultrasonic sensor data) are currently unused.
            break
        }
    }

    // Assemble packets received on the VIDEO characteristic and pass each complete frame to YOLO.
    private func receiveVideo(_ packet: Data) {
        let droppedBefore = video.dropped
        let frame = video.append(packet)
        if video.dropped != droppedBefore { updateVideoStatus() }
        if let frame { handleFrame(frame) }
    }

    private func handleFrame(_ frame: VideoFramer.Frame) {
        // Determine visual-alert age from when the frame was fully received.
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
        // Drop this frame if the previous one is still being analyzed, avoiding a growing backlog.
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

    private func finishAudio() {
        guard let clip = audio.finish() else { return }
        logLevel(clip)
        saveLastRecording(clip.wav)
        if let expected = clip.expectedBytes, expected != clip.receivedBytes {
            addLog("Incomplete recording: received \(clip.receivedBytes) / \(expected) bytes")
        }
        addLog(String(format: "Recorded %.1f s, recognizing on the iPhone…", clip.seconds))
        let transcriber = self.transcriber
        navigateLocally { [weak self] navigator in
            try await navigator.setDestination(recording: clip.wav, transcriber: transcriber) { error in
                self?.addLog("Recognition failed: \(error.localizedDescription)")
            }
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

    // Save the latest recording as Documents/last_recording.wav for playback via Xcode or devicectl.
    private func saveLastRecording(_ wav: Data) {
        guard let folder = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        try? wav.write(to: folder.appendingPathComponent("last_recording.wav"))
    }

    // MARK: - UI actions

    /// Switch between Real Mode (the default) and Test Mode. Switching to the current mode does nothing.
    func enter(_ newMode: Mode) {
        guard mode != newMode else { return }
        mode = newMode
        switch newMode {
        case .real:
            // Real Mode does not accept simulated locations.
            location.allowSimulated = false
            addLog("Back to Real Mode: using only the real ESP32 and real GPS")
        case .test:
            location.allowSimulated = true
            addLog("Entered Test Mode")
        }
    }

    /// End navigation, clear the route, and remove queued or in-flight speech.
    func endNavigation() {
        addLog("Navigation ended")
        voice.endNavigation()
        instruction = Self.statusText["ended"] ?? "Navigation ended"
        lastNavStatus = "ended"
        localNav.endNavigation()
        sendToDevice(["t": "nav", "status": "ended"])
    }

    /// Ask the ESP32 to record a destination, as if its recording button were pressed.
    func requestRecording() {
        guard ble.isReady, recordingStatus == nil else { return }
        sendToDevice(["t": "record"])
        addLog("Asked the ESP32 to start recording")
        setRecording(Self.recordingWaiting, timeout: 3,
                     timeoutLog: "No response from the ESP32: it may already be recording, or the firmware doesn't support app recording yet (update navaid/ble.py and nav_main.py)")
    }

    // Record for 5 seconds, then allow about 10 seconds for upload.
    private static let recordingTimeout: TimeInterval = 40

    private func handleRecordReply(_ message: [String: Any]) {
        switch message["state"] as? String {
        case "start":
            let seconds = (message["seconds"] as? NSNumber)?.intValue ?? 5
            addLog("ESP32 started recording for \(seconds) s. Say your destination")
            setRecording(Self.recordingActive, timeout: Self.recordingTimeout, timeoutLog: "No recording received from the ESP32")
        case "busy":
            addLog("The ESP32 is sounding an emergency alert and can't record right now. Try again shortly")
            setRecording(nil)
        default:
            break
        }
    }

    // On timeout, restore the button and write a log entry.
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

    /// Enter a destination directly without recording on the ESP32 (for testing).
    func sendTestDestination(_ text: String) {
        guard mode == .test else { return }
        addLog("Test destination: \(text)")
        navigateLocally { try await $0.setDestination(heard: text) }
    }

    /// Navigation status checks whether a Google key is configured; actual availability is known after the first request.
    func checkNavigation() {
        let key = UserDefaults.standard.string(forKey: Self.googleKeyKey) ?? ""
        navStatus = key.trimmingCharacters(in: .whitespaces).isEmpty
            ? "Google API key not set (enter it in Settings)" : "Local navigation (Google)"
    }

    // MARK: - On-device navigation

    /// Call Google directly from iPhone, display and speak heard/dest/nav replies, and forward them to the ESP32.
    private func navigateLocally(
        _ call: @escaping (LocalNavigator) async throws -> [[String: Any]],
        done: (() -> Void)? = nil
    ) {
        let navigator = localNav
        Task {
            defer { done?() }
            do {
                let replies = try await call(navigator)
                navStatus = "Local navigation (Google)"
                for reply in replies {
                    show(reply)
                    sendToDevice(reply)
                }
            } catch {
                navStatus = "Error"
                addLog("Google request failed: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Route speech

    /// Speak text in Test Mode.
    func speak(_ text: String) {
        voice.sayTest(text)
    }

    // Speaker test in Test Mode: played only by the ESP32 speaker, never on the iPhone.
    func speakOnESP32(_ text: String) {
        addLog("Speaker test: \(text)")
        voice.sayOnDeviceOnly(text)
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
        // Sending has no effect when the ESP32 is disconnected.
        ble.send(DeviceMessage.encode(message))
    }

    /// Display a navigation reply in the UI.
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
        print("[NavAid] \(text)")          // Also visible in the Xcode console.
    }
}
