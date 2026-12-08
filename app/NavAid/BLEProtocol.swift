import CoreGraphics
import Foundation

// Bluetooth protocol shared with docs/ble_protocol.md and the ESP32 firmware.
enum NavAidBLE {
    static let deviceName = "NavAid"
    static let serviceUUID = "ECA0D6CE-14EC-4EE6-8A95-332AFF8B42D4"
    /// ESP32 to iPhone: newline-terminated JSON messages (notify).
    static let txUUID = "81E9E9B4-88EE-46F0-BB3F-BB276BBB7939"
    /// ESP32 to iPhone: raw PCM recording data (notify).
    static let audioUUID = "72AF6DDF-3A78-489A-8D63-D5432587E214"
    /// ESP32 to iPhone: RGB565 camera video packets with a 6-byte header (notify).
    static let videoUUID = "67B1D4F3-E28C-48B6-9C13-4D96B137F470"
    /// iPhone to ESP32: newline-terminated JSON messages (write).
    static let rxUUID = "B1563454-43C7-4E07-AC64-5E5B8706901C"
    /// iPhone to ESP32: speech for playback, with a 12-byte header followed by PCM (write without response).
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
        // Discard data without a newline to prevent unbounded memory growth.
        if buffer.count > maxLineBytes { buffer.removeAll() }
        return lines
    }

    mutating func reset() {
        buffer.removeAll()
    }
}

enum DeviceMessage {
    /// Encode a dictionary as newline-terminated JSON with sorted keys for deterministic output.
    static func encode(_ message: [String: Any]) -> Data {
        var data = (try? JSONSerialization.data(withJSONObject: message, options: [.sortedKeys])) ?? Data("{}".utf8)
        data.append(0x0A)
        return data
    }

    static func decode(_ line: Data) -> [String: Any]? {
        (try? JSONSerialization.jsonObject(with: line)) as? [String: Any]
    }
}

/// Collect an ESP32 recording: audio_start, PCM chunks, then audio_end.
struct AudioCollector {
    struct Clip {
        let wav: Data
        let receivedBytes: Int
        let expectedBytes: Int?
        let seconds: Double
        // Peak and RMS volume as a fraction of full scale (0...1); applies to 16-bit recordings.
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

// VIDEO frame assembly: each packet contains a frame ID, offset, total frame length (little-endian UInt16), and RGB565 data.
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
    // Number of incomplete or discarded frames.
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
            // On missing or out-of-order packets, discard the partial frame and wait for the next frame's first packet.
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

// RGB565 uses 2 bytes per pixel: 5 red bits, 6 green bits, and 5 blue bits. bigEndian means high byte first.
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

// A SPEAKER clip has an "NVSP" header, clip ID (UInt16), sample rate (UInt16), PCM byte count (little-endian UInt32), then PCM.
// Parsing is independent of write boundaries; the ESP32 can concatenate received bytes.
enum SpeakerStream {
    static let magic = Data("NVSP".utf8)
    static let headerBytes = 12
    // Maximum clip duration is about 12 seconds at 8 kHz, 16-bit.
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

    // Clip ID: high 2 bits are the category (0 route, 1 visual alert); low 14 bits are the sequence number.
    // Only firmware that replied with hello v2 interprets the category; older firmware treats it as a plain ID.
    static func clipID(sequence: UInt16, kind: SpeechKind) -> UInt16 {
        kind.rawValue << 14 | (sequence & 0x3FFF)
    }
}

// Speech queued for the SPEAKER characteristic. Each packet is at least 20 bytes, so the first packet includes the full 12-byte header.
struct SpeakerOutbox {
    private var clips: [(id: UInt16, chunks: [Data], next: Int, sentBytes: Int)] = []

    var isEmpty: Bool { clips.isEmpty }

    // Inspect which clip the next packet belongs to and whether it is the clip's last packet, without consuming it.
    var upcoming: (id: UInt16, last: Bool)? {
        clips.first.map { ($0.id, $0.next + 1 == $0.chunks.count) }
    }

    mutating func add(id: UInt16, stream: Data, chunkSize: Int) {
        let chunks = SpeakerStream.chunks(stream, size: chunkSize)
        if !chunks.isEmpty { clips.append((id, chunks, 0, 0)) }
    }

    // Return the next packet; last is true when it completes the clip.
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

    // Stop a clip: it may be unsent, partially sent (returning bytes sent, including the header), or no longer queued.
    mutating func abort(id: UInt16) -> ClipAbort {
        guard let index = clips.firstIndex(where: { $0.id == id }) else { return .notQueued }
        let clip = clips.remove(at: index)
        return clip.sentBytes > 0 ? .partial(clip.sentBytes) : .unsent
    }

    mutating func removeAll() {
        clips.removeAll()
    }
}

/// Add a 44-byte WAV header to raw PCM so speech recognizers can read it.
enum WAV {
    // Peak and RMS of 16-bit little-endian PCM as a fraction of full scale.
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
        wav.appendLittleEndian(UInt32(16))                               // fmt chunk length
        wav.appendLittleEndian(UInt16(1))                        // 1 = PCM
        wav.appendLittleEndian(UInt16(channels))
        wav.appendLittleEndian(UInt32(sampleRate))
        wav.appendLittleEndian(UInt32(sampleRate * blockAlign))          // Bytes per second.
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
