// 旧版 ESP32 拍照通道：TX 发 img_start / img_end，IMAGE 特征发 JPEG。
// 固件已改为 VIDEO 特征发 RGB565 视频（见 esp32_file/README.md），这个文件不参与编译，确认不再需要后删除。

import Foundation
import UIKit

extension NavAidBLE {
    // ESP32 → iPhone：摄像头拍的 JPEG 图片（notify）
    static let imageUUID = "D76F0B2A-B88F-42E8-9B21-169587F99864"
}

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

// 以下是原来 Bridge / FakeDevice / BLEManager 里处理 JPEG 的代码

/*
 BLEManager：
     private let imageID = CBUUID(string: NavAidBLE.imageUUID)
     var onImage: ((Data) -> Void)?
     discoverCharacteristics([txID, audioID, imageID, rxID], for: service)
     case txID, audioID, imageID: peripheral.setNotifyValue(true, for: characteristic)
     case imageID: onImage?(value)

 Bridge：
     private var images = ImageCollector()
     ble.onImage = { [weak self] chunk in self?.receiveImage(chunk) }

     case "img_start":
         images.start(message)
     case "img_end":
         finishImage()

     // IMAGE 特征收到的图片数据
     func receiveImage(_ chunk: Data) {
         images.append(chunk)
     }

     // 收完一张图：在 iPhone 上跑 YOLO，结果显示在屏幕上并发给 ESP32
     private func finishImage() {
         guard let frame = images.finish() else { return }
         guard let image = UIImage(data: frame.jpeg), let cgImage = image.cgImage else {
             let expected = frame.expectedBytes.map { " / \($0)" } ?? ""
             addLog("图片解码失败：收到 \(frame.jpeg.count)\(expected) 字节")
             return
         }
         // 上一张还在识别就丢掉这张，避免越积越多
         guard !detecting else { return }
         detecting = true
         Task {
             defer { detecting = false }
             do {
                 let result = try await detector.detect(cgImage)
                 cameraImage = image
                 obstacles = result.obstacles
                 cameraStatus = String(
                     format: "%d×%d，%.0f KB，蓝牙传输 %.1f 秒，识别 %.0f 毫秒",
                     cgImage.width, cgImage.height, Double(frame.jpeg.count) / 1024,
                     frame.transferSeconds, result.milliseconds
                 )
                 sendToDevice(Self.obstacleMessage(result.obstacles))
                 let summary = result.obstacles.prefix(3).map { "\($0.name)（\($0.positionName)）" }
                     .joined(separator: "、")
                 if summary != lastObstacleSummary {
                     lastObstacleSummary = summary
                     addLog("障碍物：\(summary.isEmpty ? "没有" : summary)")
                 }
             } catch {
                 cameraStatus = "识别失败：\(error.localizedDescription)"
                 addLog(cameraStatus)
             }
         }
     }

 FakeDevice：
     func sendTestImage() {
         guard let url = Bundle.main.url(forResource: "test_image", withExtension: "jpg"),
               let jpeg = try? Data(contentsOf: url) else {
             bridge?.addLog("找不到 test_image.jpg，无法模拟拍照")
             return
         }
         bridge?.addLog("模拟拍照：发送测试图片")
         sendLine(["t": "img_start", "bytes": jpeg.count])
         for offset in stride(from: 0, to: jpeg.count, by: chunkSize) {
             bridge?.receiveImage(jpeg.subdata(in: offset..<min(offset + chunkSize, jpeg.count)))
         }
         sendLine(["t": "img_end"])
     }
*/
