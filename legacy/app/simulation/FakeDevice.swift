import Foundation
import UIKit

final class FakeDevice {
    private let chunkSize = 180

    private weak var bridge: Bridge?
    private var pending: Task<Void, Never>?
    private var lastNav = ""
    private var frameID: UInt16 = 0
    private var speakerClips = SpeakerAssembler()

    init(bridge: Bridge) {
        self.bridge = bridge
    }

    func start() {

        pending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            if Task.isCancelled { return }
            self?.sendRecording()
            try? await Task.sleep(for: .seconds(2))
            if Task.isCancelled { return }
            self?.sendTestImage()
        }
    }

    // Match the real ESP32: resize the test image to 160×120 RGB565 and send VIDEO packets.
    func sendTestImage() {
        guard let url = Bundle.main.url(forResource: "test_image", withExtension: "jpg"),
              let image = UIImage(contentsOfFile: url.path)?.cgImage,
              let pixels = RGB565.encode(
                  image, width: VideoFramer.width, height: VideoFramer.height,
                  bigEndian: !UserDefaults.standard.bool(forKey: Bridge.swapColorBytesKey)
              ) else {
            bridge?.addLog("找不到 test_image.jpg，无法模拟拍照")
            return
        }
        bridge?.addLog("模拟拍照：发送一帧测试视频")
        frameID &+= 1
        for packet in RGB565.packets(pixels, frameID: frameID, maxNotify: chunkSize) {
            bridge?.receiveVideo(packet)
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

    // Match the real ESP32 by receiving 182-byte packets and assembling speech clips.
    func receiveSpeaker(_ stream: Data) {
        for chunk in SpeakerStream.chunks(stream, size: 182) {
            for clip in speakerClips.append(chunk) {
                let seconds = Double(clip.pcm.count) / Double(clip.sampleRate * 2)
                bridge?.addLog(String(format: "→ ESP32 扬声器：语音 #%d，%.1f 秒，%d 字节", clip.id, seconds, clip.pcm.count))
            }
        }
    }

    func receive(_ message: [String: Any]) {
        if message["t"] as? String == "nav" {
            // Navigation instructions arrive every 2 seconds; do not record duplicates when status and next step are unchanged.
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

    /// Read the bundled test recording (16 kHz, mono, 16-bit WAV) and return its PCM data without the header.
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
