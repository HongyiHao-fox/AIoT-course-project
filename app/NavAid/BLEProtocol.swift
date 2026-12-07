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
    /// 字典 -> 一行 JSON（带 \n）。键按字母排序，同样的消息每次编码都一样
    static func encode(_ message: [String: Any]) -> Data {
        var data = (try? JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])) ?? Data("{}".utf8)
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
        // 音量，占满量程的比例（0…1）：峰值和均方根。只算 16 位录音
        let peak: Double
        let rms: Double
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
        let level = bitsPerSample == 16 ? WAV.level(pcm16: pcm) : (peak: 0, rms: 0)
        return Clip(
            wav: WAV.wrap(pcm: pcm, sampleRate: sampleRate, bitsPerSample: bitsPerSample, channels: channels),
            receivedBytes: pcm.count,
            expectedBytes: expectedBytes,
            seconds: bytesPerSecond > 0 ? Double(pcm.count) / bytesPerSecond : 0,
            peak: level.peak,
            rms: level.rms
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

    // 片段号：高 2 位是类别（0 路线、1 视觉提醒），低 14 位是序号。
    // 只有回过 hello v2 的固件才看类别；旧固件当成普通编号
    static func clipID(sequence: UInt16, kind: SpeechKind) -> UInt16 {
        kind.rawValue << 14 | (sequence & 0x3FFF)
    }
}

// 等着写进 SPEAKER 特征的语音，按片段排队。每包至少 20 字节，所以发出去的第一包总带着完整的 12 字节片头
struct SpeakerOutbox {
    private var clips: [(id: UInt16, chunks: [Data], next: Int, sentBytes: Int)] = []

    var isEmpty: Bool { clips.isEmpty }

    // 下一包属于哪一句、是不是这一句的最后一包（只看不取）
    var upcoming: (id: UInt16, last: Bool)? {
        clips.first.map { ($0.id, $0.next + 1 == $0.chunks.count) }
    }

    mutating func add(id: UInt16, stream: Data, chunkSize: Int) {
        let chunks = SpeakerStream.chunks(stream, size: chunkSize)
        if !chunks.isEmpty { clips.append((id, chunks, 0, 0)) }
    }

    // 下一包；last 表示写完这一包这一段就发完了
    mutating func next() -> (chunk: Data, id: UInt16, last: Bool)? {
        guard !clips.isEmpty else { return nil }
        let id = clips[0].id
        let chunk = clips[0].chunks[clips[0].next]
        clips[0].next += 1
        clips[0].sentBytes += chunk.count
        let last = clips[0].next == clips[0].chunks.count
        if last { clips.removeFirst() }
        return (chunk, id, last)
    }

    // 停发一段：还没开始发、发了一部分（返回已发字节数，包括片头）、或者已经不在队列里
    mutating func abort(id: UInt16) -> ClipAbort {
        guard let index = clips.firstIndex(where: { $0.id == id }) else { return .notQueued }
        let clip = clips.remove(at: index)
        return clip.sentBytes > 0 ? .partial(clip.sentBytes) : .unsent
    }

    mutating func removeAll() {
        clips.removeAll()
    }
}

/// 给原始 PCM 加上 44 字节的 WAV 文件头，云端就能直接识别
enum WAV {
    // 16 位小端 PCM 的峰值和均方根，占满量程的比例
    static func level(pcm16 pcm: Data) -> (peak: Double, rms: Double) {
        let count = pcm.count / 2
        guard count > 0 else { return (0, 0) }
        var peak = 0
        var squares = 0.0
        pcm.withUnsafeBytes { raw in
            for index in 0..<count {
                let sample = Int(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self)))
                peak = max(peak, abs(sample))
                squares += Double(sample * sample)
            }
        }
        return (min(1, Double(peak) / 32767), (squares / Double(count)).squareRoot() / 32767)
    }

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
