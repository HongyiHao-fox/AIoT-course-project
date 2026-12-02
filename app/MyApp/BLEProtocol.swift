import Foundation

// 蓝牙协议（和 docs/ble_protocol.md、ESP32 固件保持一致）
enum NavAidBLE {
    static let deviceName = "NavAid"
    static let serviceUUID = "ECA0D6CE-14EC-4EE6-8A95-332AFF8B42D4"
    /// ESP32 → iPhone：JSON 消息，每条以 \n 结尾（notify）
    static let txUUID = "81E9E9B4-88EE-46F0-BB3F-BB276BBB7939"
    /// ESP32 → iPhone：录音的原始 PCM 数据（notify）
    static let audioUUID = "72AF6DDF-3A78-489A-8D63-D5432587E214"
    /// ESP32 → iPhone：摄像头拍的 JPEG 图片（notify）
    static let imageUUID = "D76F0B2A-B88F-42E8-9B21-169587F99864"
    /// iPhone → ESP32：JSON 消息，每条以 \n 结尾（write）
    static let rxUUID = "B1563454-43C7-4E07-AC64-5E5B8706901C"
}

struct LineFramer {
    private var buffer = Data()
    var maxLineBytes = 8192

    mutating func append(_ chunk: Data) -> [Data] {
        buffer.append(chunk)
        var lines: [Data] = []
        while let newline = buffer.firstIndex(of: 0x0A) {
            var line = Data(buffer[buffer.startIndex..<newline])
            buffer.removeSubrange(buffer.startIndex...newline)
            if line.last == 0x0D { line.removeLast() }
            if !line.isEmpty { lines.append(line) }
        }
        // 一直没有换行说明数据乱了，丢掉，避免内存越来越大
        if buffer.count > maxLineBytes { buffer.removeAll() }
        return lines
    }

    mutating func reset() {
        buffer.removeAll()
    }
}

enum DeviceMessage {
    /// 字典 -> 一行 JSON（带 \n）
    static func encode(_ message: [String: Any]) -> Data {
        var data = (try? JSONSerialization.data(withJSONObject: message)) ?? Data("{}".utf8)
        data.append(0x0A)
        return data
    }

    static func decode(_ line: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
    }
}

/// 收集 ESP32 发来的录音：audio_start → 很多 PCM 数据块 → audio_end
struct AudioCollector {
    struct Clip {
        let wav: Data
        let receivedBytes: Int
        let expectedBytes: Int?
        let seconds: Double
    }

    private(set) var isActive = false
    private var sampleRate = 16000
    private var bitsPerSample = 16
    private var channels = 1
    private var expectedBytes: Int?
    private var pcm = Data()
    let maxBytes = 2_000_000

    mutating func start(_ message: [String: Any]) {
        sampleRate = message["rate"] as? Int ?? 16000
        bitsPerSample = message["bits"] as? Int ?? 16
        channels = message["ch"] as? Int ?? 1
        expectedBytes = message["bytes"] as? Int
        pcm.removeAll(keepingCapacity: true)
        isActive = true
    }

    mutating func append(_ chunk: Data) {
        guard isActive, pcm.count + chunk.count <= maxBytes else { return }
        pcm.append(chunk)
    }

    mutating func finish() -> Clip? {
        guard isActive else { return nil }
        isActive = false
        let bytesPerSecond = Double(sampleRate * channels * bitsPerSample / 8)
        return Clip(
            wav: WAV.wrap(pcm: pcm, sampleRate: sampleRate, bitsPerSample: bitsPerSample, channels: channels),
            receivedBytes: pcm.count,
            expectedBytes: expectedBytes,
            seconds: bytesPerSecond > 0 ? Double(pcm.count) / bytesPerSecond : 0
        )
    }
}

/// 给原始 PCM 加上 44 字节的 WAV 文件头，云端就能直接识别
// 收集 ESP32 发来的一张图片：img_start → 很多 JPEG 数据块 → img_end
struct ImageCollector {
    struct Frame {
        let jpeg: Data
        let expectedBytes: Int?
        /// 从 img_start 到 img_end 用了多久（蓝牙传输时间）
        let transferSeconds: Double
    }

    private(set) var isActive = false
    private var expectedBytes: Int?
    private var started = Date()
    private var jpeg = Data()
    let maxBytes = 500_000

    mutating func start(_ message: [String: Any]) {
        expectedBytes = message["bytes"] as? Int
        jpeg.removeAll(keepingCapacity: true)
        started = Date()
        isActive = true
    }

    mutating func append(_ chunk: Data) {
        guard isActive, jpeg.count + chunk.count <= maxBytes else { return }
        jpeg.append(chunk)
    }

    mutating func finish() -> Frame? {
        guard isActive else { return nil }
        isActive = false
        return Frame(jpeg: jpeg, expectedBytes: expectedBytes, transferSeconds: Date().timeIntervalSince(started))
    }
}

enum WAV {
    static func wrap(pcm: Data, sampleRate: Int, bitsPerSample: Int, channels: Int) -> Data {
        let blockAlign = channels * bitsPerSample / 8
        var wav = Data()
        wav.append(Data("RIFF".utf8))
        wav.appendLittleEndian(UInt32(36 + pcm.count))
        wav.append(Data("WAVE".utf8))
        wav.append(Data("fmt ".utf8))
        wav.appendLittleEndian(UInt32(16))                       // fmt 块长度
        wav.appendLittleEndian(UInt16(1))                        // 1 = PCM
        wav.appendLittleEndian(UInt16(channels))
        wav.appendLittleEndian(UInt32(sampleRate))
        wav.appendLittleEndian(UInt32(sampleRate * blockAlign))  // 每秒字节数
        wav.appendLittleEndian(UInt16(blockAlign))
        wav.appendLittleEndian(UInt16(bitsPerSample))
        wav.append(Data("data".utf8))
        wav.appendLittleEndian(UInt32(pcm.count))
        wav.append(pcm)
        return wav
    }
}

extension Data {
    mutating func appendLittleEndian<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }
}
