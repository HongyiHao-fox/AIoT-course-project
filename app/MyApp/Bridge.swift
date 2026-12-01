import Combine
import CoreLocation
import Foundation

/// 中转站：ESP32 →（蓝牙）→ iPhone →（网络）→ 云端，再把云端的回复发回 ESP32
final class Bridge: ObservableObject {
    /// App 启动时就创建，这样被系统在后台叫醒时蓝牙也能马上恢复
    static let shared = Bridge()

    struct LogEntry: Identifiable {
        let id = UUID()
        let text: String
    }

    static let serverURLKey = "serverURL"
    static let tokenKey = "deviceToken"
    static let simulateKey = "simulateDevice"
    /// 位置来源："phone" = iPhone 的 GPS（默认），"esp32" = ESP32 的 GPS 模块
    static let locationSourceKey = "locationSource"

    private static let statusText = [
        "ok": "正常",
        "arrived": "已到达",
        "no_destination": "还没有目的地",
        "waiting_for_gps": "等待 GPS",
        "place_not_found": "没找到这个地点",
        "route_not_found": "找不到路线",
        "not_understood": "没听清，请再说一次",
    ]

    let ble = BLEManager()
    let location = LocationProvider()

    @Published private(set) var lastGPS = "—"
    @Published private(set) var heard = "—"
    @Published private(set) var destination = "—"
    @Published private(set) var instruction = "—"
    @Published private(set) var cloudStatus = "还没有连接"
    @Published private(set) var simulating = false
    @Published private(set) var log: [LogEntry] = []

    enum Mode: String, Hashable {
        case real, test
    }

    /// 当前模式；nil = 还在首页，没有选
    @Published private(set) var mode: Mode?

    private var framer = LineFramer()
    private var audio = AudioCollector()
    private var fakeDevice: FakeDevice?
    private var gpsInFlight = false
    private var lastGPSUpload = Date.distantPast
    private var lastNavStatus = ""
    private var loggedIgnoredGPS = false
    /// GPS 最多每 2 秒上传一次
    private let gpsInterval: TimeInterval = 2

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
        ble.onReadyChange = { [weak self] ready in
            guard let self else { return }
            self.addLog(ready ? "ESP32 已连接" : "ESP32 已断开")
            if ready {
                self.framer.reset()
                // 真的 ESP32 连上了，就不再模拟
                if self.simulating {
                    self.setSimulation(false)
                    self.addLog("检测到真的 ESP32，已自动关闭模拟")
                }
            }
        }
        location.onLocation = { [weak self] fix in self?.receivePhoneLocation(fix) }
        if usesPhoneGPS {
            location.start()
        }
        // 模拟开关不跨启动保存：每次打开 App 默认用真的 ESP32。
        // 只有用启动参数 -simulateDevice YES 启动时才自动模拟（模拟器测试用）。
        let launchedForSimulation = ProcessInfo.processInfo.arguments.contains("-" + Self.simulateKey)
            && UserDefaults.standard.bool(forKey: Self.simulateKey)
        UserDefaults.standard.removeObject(forKey: Self.simulateKey)  // 清掉旧版本保存的"开"
        if launchedForSimulation {
            setSimulation(true)
        }
    }

    /// 切换位置来源：iPhone 的 GPS 或 ESP32 的 GPS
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

    /// iPhone 定位到新位置：和 ESP32 的 GPS 消息走同一条路发给云端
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

    // MARK: - 来自 ESP32 的数据（真蓝牙和模拟设备都走这里）

    /// TX 特征收到的数据块，拼成整行再处理
    func receiveTX(_ chunk: Data) {
        for line in framer.append(chunk) {
            handleLine(line)
        }
    }

    /// AUDIO 特征收到的录音数据
    func receiveAudio(_ chunk: Data) {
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
                // 正在用 iPhone 的 GPS，ESP32 发来的位置不用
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
        case "audio_end":
            finishAudio()
        default:
            // 其他消息（以后的新传感器）原样交给云端处理
            relay { try await $0.sendMessage(line) }
        }
    }

    private func handleGPS(_ message: [String: Any], line: Data) {
        if let lat = message["lat"] as? Double, let lng = (message["lng"] ?? message["lon"]) as? Double {
            lastGPS = String(format: "%.6f, %.6f", lat, lng)
        }
        guard !gpsInFlight, Date().timeIntervalSince(lastGPSUpload) >= gpsInterval else { return }
        gpsInFlight = true
        lastGPSUpload = Date()
        relay({ try await $0.sendMessage(line) }, done: { [weak self] in self?.gpsInFlight = false })
    }

    private func finishAudio() {
        guard let clip = audio.finish() else { return }
        if let expected = clip.expectedBytes, expected != clip.receivedBytes {
            addLog("录音不完整：收到 \(clip.receivedBytes) / \(expected) 字节")
        }
        addLog(String(format: "录音 %.1f 秒，正在上传识别…", clip.seconds))
        relay { try await $0.sendAudio(wav: clip.wav) }
    }

    // MARK: - 来自界面的操作

    /// 进入真实模式 / 测试模式
    func enter(_ newMode: Mode) {
        mode = newMode
        switch newMode {
        case .real:
            // 真实模式：不模拟 ESP32，只用 iPhone 的真实 GPS
            setSimulation(false)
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
        setSimulation(false)
        mode = nil
    }

    /// 不用 ESP32 录音，直接输入目的地（测试用）
    func sendTestDestination(_ text: String) {
        guard mode != .real else { return }
        let line = DeviceMessage.encode(["t": "dest_text", "text": text])
        addLog("测试目的地：\(text)")
        relay { try await $0.sendMessage(line) }
    }

    func checkCloud() {
        Task {
            do {
                cloudStatus = try await cloud.health()
            } catch {
                cloudStatus = "连不上：\(error.localizedDescription)"
            }
        }
    }

    /// 打开 / 关闭模拟 ESP32（在模拟器里或没有硬件时测试）
    func setSimulation(_ on: Bool) {
        guard on != simulating, !(on && mode == .real) else { return }
        simulating = on
        if on {
            let device = FakeDevice(bridge: self)
            fakeDevice = device
            framer.reset()
            addLog("模拟 ESP32 已开始")
            device.start()
        } else {
            fakeDevice?.stop()
            fakeDevice = nil
            addLog("模拟 ESP32 已停止")
        }
    }

    /// 模拟设备：再按一次按键，重新发送录音
    func resendSimulatedRecording() {
        fakeDevice?.sendRecording()
    }

    // MARK: - 转发

    /// 调用云端，把回复逐条发给 ESP32
    private func relay(
        _ call: @escaping (CloudClient) async throws -> [[String: Any]],
        done: (() -> Void)? = nil
    ) {
        let client = cloud
        Task {
            defer { done?() }
            do {
                let replies = try await call(client)
                cloudStatus = "正常"
                for reply in replies {
                    show(reply)
                    sendToDevice(reply)
                }
            } catch {
                cloudStatus = "出错"
                addLog("云端请求失败：\(error.localizedDescription)")
                // 告诉 ESP32 网络有问题（固件可以用蜂鸣器提示）
                sendToDevice(["t": "error", "msg": "cloud"])
            }
        }
    }

    private func sendToDevice(_ message: [String: Any]) {
        // 真的 ESP32 连着就发给它（没连上时 send 什么都不做）；模拟时也记到日志里
        ble.send(DeviceMessage.encode(message))
        fakeDevice?.receive(message)
    }

    /// 在界面上显示云端回复
    private func show(_ reply: [String: Any]) {
        let status = reply["status"] as? String ?? ""
        let statusText = Self.statusText[status] ?? status
        switch reply["t"] as? String {
        case "heard":
            heard = reply["text"] as? String ?? ""
            if !simulating { addLog("听到：\(heard)") }
        case "dest":
            destination = status == "ok" ? (reply["name"] as? String ?? "") : statusText
            if !simulating { addLog("目的地：\(destination)") }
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
            default:
                instruction = statusText
            }
            if status != lastNavStatus {
                lastNavStatus = status
                if !simulating { addLog("导航：\(statusText)") }
            }
        default:
            break
        }
    }

    func addLog(_ text: String) {
        let time = Date().formatted(date: .omitted, time: .standard)
        log.append(LogEntry(text: "\(time)  \(text)"))
        if log.count > 50 { log.removeFirst(log.count - 50) }
        print("[NavAid] \(text)")  // Xcode 控制台里也能看到
    }
}
