import CoreGraphics
import Foundation

// 原来在 NavAid/BLEProtocol.swift 里，只有模拟 ESP32（FakeDevice）用到
extension RGB565 {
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
}
