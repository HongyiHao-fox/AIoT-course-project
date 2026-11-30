import Foundation

/// 模拟 ESP32 的按键和麦克风：没有硬件（例如在模拟器里）时测试整条流程。
/// 位置不模拟，用 iPhone 自己的 GPS。
/// 录音也拆成 180 字节一块，走的是和真蓝牙完全一样的处理路径。
final class FakeDevice {
    private let chunkSize = 180

    private weak var bridge: Bridge?
    private var pending: Task<Void, Never>?
    private var lastNav = ""

    init(bridge: Bridge) {
        self.bridge = bridge
    }

    func start() {
        // 2 秒后模拟用户按下按键，说 "Take me to the Butler Library"
        pending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            if Task.isCancelled { return }
            self?.sendRecording()
        }
    }

    func stop() {
        pending?.cancel()
        pending = nil
    }

    func sendRecording() {
        guard let pcm = Self.loadTestPCM() else {
            bridge?.addLog("找不到 test_audio.wav，无法模拟录音")
            return
        }
        bridge?.addLog("模拟按键：发送录音")
        sendLine(["t": "audio_start", "rate": 16000, "bits": 16, "ch": 1, "bytes": pcm.count])
        for offset in stride(from: 0, to: pcm.count, by: chunkSize) {
            bridge?.receiveAudio(pcm.subdata(in: offset..<min(offset + chunkSize, pcm.count)))
        }
        sendLine(["t": "audio_end"])
    }

    /// iPhone 发给 ESP32 的消息（真设备会用蜂鸣器 / 扬声器提示，这里记到日志里）
    func receive(_ message: [String: Any]) {
        if message["t"] as? String == "nav" {
            // 导航指令每 2 秒一条，状态和下一步没变就不重复记
            let key = "\(message["status"] ?? "") \(message["next"] ?? "")"
            guard key != lastNav else { return }
            lastNav = key
        }
        let json = String(decoding: DeviceMessage.encode(message).dropLast(), as: UTF8.self)
        bridge?.addLog("→ ESP32：\(json)")
    }

    private func sendLine(_ message: [String: Any]) {
        let data = DeviceMessage.encode(message)
        for offset in stride(from: 0, to: data.count, by: chunkSize) {
            bridge?.receiveTX(data.subdata(in: offset..<min(offset + chunkSize, data.count)))
        }
    }

    /// 读取 App 里自带的测试录音（16 kHz 单声道 16 位 WAV），返回去掉文件头的 PCM
    static func loadTestPCM() -> Data? {
        guard let url = Bundle.main.url(forResource: "test_audio", withExtension: "wav"),
              let wav = try? Data(contentsOf: url), wav.count > 12 else { return nil }
        var offset = 12
        while offset + 8 <= wav.count {
            let id = String(decoding: wav[offset..<offset + 4], as: UTF8.self)
            let size = Int(wav[offset + 4]) | Int(wav[offset + 5]) << 8
                | Int(wav[offset + 6]) << 16 | Int(wav[offset + 7]) << 24
            if id == "data" {
                return wav.subdata(in: (offset + 8)..<min(offset + 8 + size, wav.count))
            }
            offset += 8 + size + (size & 1)
        }
        return nil
    }
}
