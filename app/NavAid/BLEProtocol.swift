import CoreGraphics
import Foundation

// 蓝牙协议（和 docs/ble_protocol.md、ESP32 固件保持一致）
enum NavAidBLE {
    static let deviceName = "NavAid"
    static let serviceUUID = "ECA0D6CE-14EC-4EE6-8A95-332AFF8B42D4"
    /// ESP32 → iPhone：JSON 消息，每条以 \n 结尾（notify）
    static let txUUID = "81E9E9B4-88EE-46F0-BB3F-BB276BBB7939"
    /// ESP32 → iPhone：录音的原始 PCM 数据（notify）
    static let audioUUID = "72AF6DDF-3A78-489A-8D63-D5432587E214"
    /// ESP32 → iPhone：摄像头的 RGB565 视频分包，每包开头 6 字节包头（notify）
    static let videoUUID = "67B1D4F3-E28C-48B6-9C13-4D96B137F470"
    /// iPhone → ESP32：JSON 消息，每条以 \n 结尾（write）
    static let rxUUID = "B1563454-43C7-4E07-AC64-5E5B8706901C"
    /// iPhone → ESP32：给扬声器播放的语音，12 字节片头 + PCM（write without response）
    static let speakerUUID = "1314016D-65DB-4D72-929F-119DEE8B1BEA"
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

// VIDEO 特征的组帧：每包 = 帧号、帧内偏移、整帧长度（都是小端 UInt16）+ RGB565 数据
struct VideoFramer {
    static let width = 160
    static let height = 120
    static let frameBytes = width * height * 2
    static let headerBytes = 6

    struct Frame {
        let id: UInt16
        let pixels: Data
    }

    private var frameID: UInt16?
    private var buffer = Data()
    // 收了一半就断掉、被丢弃的帧数
    private(set) var dropped = 0

    mutating func append(_ packet: Data) -> Frame? {
        let bytes = [UInt8](packet)
        guard bytes.count > Self.headerBytes else { return nil }
        let id = UInt16(bytes[0]) | UInt16(bytes[1]) << 8
        let offset = Int(bytes[2]) | Int(bytes[3]) << 8
        let total = Int(bytes[4]) | Int(bytes[5]) << 8
        let payload = bytes[Self.headerBytes...]
        guard total == Self.frameBytes, offset + payload.count <= total else {
            discard()
            return nil
        }
        if offset == 0 {
            discard()
            frameID = id
        } else if frameID != id || offset != buffer.count {
            // 缺包或乱序：丢掉半帧，等下一帧的首包（刚订阅时收到帧中间的包也走这里）
            discard()
            return nil
        }
        buffer.append(contentsOf: payload)
        guard buffer.count == total else { return nil }
        let frame = Frame(id: id, pixels: buffer)
        frameID = nil
        buffer = Data()
        return frame
    }

    mutating func reset() {
        frameID = nil
        buffer.removeAll()
    }

    private mutating func discard() {
        if frameID != nil && !buffer.isEmpty { dropped += 1 }
        reset()
    }
}

// RGB565 每个像素 2 字节：5 位红、6 位绿、5 位蓝。bigEndian = 高字节在前（ESP32 摄像头驱动的常见顺序）
enum RGB565 {
    static func image(_ pixels: Data, width: Int, height: Int, bigEndian: Bool) -> CGImage? {
        let count = width * height
        guard pixels.count == count * 2 else { return nil }
        var rgba = [UInt8](repeating: 255, count: count * 4)
        pixels.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: UInt8.self)
            for i in 0..<count {
                let first = UInt16(src[2 * i]), second = UInt16(src[2 * i + 1])
                let value = bigEndian ? first << 8 | second : second << 8 | first
                let r = UInt8(value >> 11 & 0x1F), g = UInt8(value >> 5 & 0x3F), b = UInt8(value & 0x1F)
                rgba[4 * i] = r << 3 | r >> 2
                rgba[4 * i + 1] = g << 2 | g >> 4
                rgba[4 * i + 2] = b << 3 | b >> 2
            }
        }
        guard let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )
    }

    // 把任意图片缩放成 RGB565（模拟 ESP32 摄像头用）
    static func encode(_ image: CGImage, width: Int, height: Int, bigEndian: Bool) -> Data? {
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = rgba.withUnsafeMutableBytes { buffer -> Bool in
            guard let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
            ) else { return false }
            context.interpolationQuality = .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else { return nil }
        var pixels = Data(capacity: width * height * 2)
        for i in 0..<(width * height) {
            let value = UInt16(rgba[4 * i] >> 3) << 11 | UInt16(rgba[4 * i + 1] >> 2) << 5 | UInt16(rgba[4 * i + 2] >> 3)
            let high = UInt8(value >> 8), low = UInt8(value & 0xFF)
            pixels.append(contentsOf: bigEndian ? [high, low] : [low, high])
        }
        return pixels
    }

    // 按固件 send_video_chunk 的格式切包
    static func packets(_ pixels: Data, frameID: UInt16, maxNotify: Int = 180) -> [Data] {
        let capacity = maxNotify - VideoFramer.headerBytes
        return stride(from: 0, to: pixels.count, by: capacity).map { offset in
            var packet = Data()
            packet.appendLittleEndian(frameID)
            packet.appendLittleEndian(UInt16(offset))
            packet.appendLittleEndian(UInt16(pixels.count))
            packet.append(pixels.subdata(in: offset..<min(offset + capacity, pixels.count)))
            return packet
        }
    }
}

// SPEAKER 特征的一段语音：片头 "NVSP"、片段号 UInt16、采样率 UInt16、PCM 字节数 UInt32（小端），后面紧跟 PCM。
// 不依赖每次写入的边界：ESP32 把收到的字节接起来就能解析
enum SpeakerStream {
    static let magic = Data("NVSP".utf8)
    static let headerBytes = 12
    // 最长约 12 秒（8 kHz、16 位）
    static let maxPCMBytes = 192_000

    static func encode(_ pcm: Data, id: UInt16, sampleRate: Int) -> Data {
        var clip = pcm.prefix(maxPCMBytes)
        if clip.count % 2 == 1 { clip.removeLast() }
        var stream = magic
        stream.appendLittleEndian(id)
        stream.appendLittleEndian(UInt16(sampleRate))
        stream.appendLittleEndian(UInt32(clip.count))
        stream.append(clip)
        return stream
    }

    static func chunks(_ stream: Data, size: Int) -> [Data] {
        let size = max(20, size)
        return stride(from: 0, to: stream.count, by: size).map {
            stream.subdata(in: $0..<min($0 + size, stream.count))
        }
    }
}

// ESP32 端应该做的解析（模拟设备用它检查发出去的数据）
struct SpeakerAssembler {
    struct Clip {
        let id: UInt16
        let sampleRate: Int
        let pcm: Data
    }

    private var buffer = Data()
    private var header: (id: UInt16, rate: Int, bytes: Int)?

    mutating func append(_ chunk: Data) -> [Clip] {
        buffer.append(chunk)
        var clips: [Clip] = []
        while true {
            if header == nil {
                // 找片头；前面不认识的字节丢掉
                guard let start = buffer.range(of: SpeakerStream.magic)?.lowerBound else {
                    buffer = Data(buffer.suffix(SpeakerStream.magic.count - 1))
                    return clips
                }
                buffer = Data(buffer[start...])
                guard buffer.count >= SpeakerStream.headerBytes else { return clips }
                let b = [UInt8](buffer.prefix(SpeakerStream.headerBytes))
                let id = UInt16(b[4]) | UInt16(b[5]) << 8
                let rate = Int(b[6]) | Int(b[7]) << 8
                let bytes = Int(b[8]) | Int(b[9]) << 8 | Int(b[10]) << 16 | Int(b[11]) << 24
                header = (id, rate, bytes)
                buffer = Data(buffer.dropFirst(SpeakerStream.headerBytes))
            }
            guard let current = header, buffer.count >= current.bytes else { return clips }
            clips.append(Clip(id: current.id, sampleRate: current.rate, pcm: Data(buffer.prefix(current.bytes))))
            buffer = Data(buffer.dropFirst(current.bytes))
            header = nil
        }
    }

    mutating func reset() {
        buffer.removeAll()
        header = nil
    }
}

/// 给原始 PCM 加上 44 字节的 WAV 文件头，云端就能直接识别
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
