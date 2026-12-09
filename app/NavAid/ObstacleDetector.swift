import CoreML
import Foundation
import Vision

nonisolated struct Obstacle: Identifiable, Sendable {
    let id = UUID()
    let label: String
    let name: String
    let confidence: Float
    let box: CGRect

    // The normalized horizontal center of the box: below 0.4 is left, above 0.6 is right, otherwise ahead.
    static let leftEdge = 0.4
    static let rightEdge = 0.6

    static func position(midX: Double) -> String {
        midX < leftEdge ? "left" : (midX > rightEdge ? "right" : "center")
    }

    var position: String {
        Self.position(midX: Double(box.midX))
    }

    var positionName: String {
        ["left": "Left", "center": "Center", "right": "Right"][position] ?? ""
    }

    // Fraction of the image covered by the box; larger boxes usually indicate closer objects.
    var area: Double {
        Double(box.width * box.height)
    }
}

nonisolated final class ObstacleDetector: @unchecked Sendable {
    // Shared so the Core ML model is loaded once; all requests run on the serial queue below.
    static let shared = ObstacleDetector()

    static let modelName = "yolo26s"
    static let inputSize: Double = 640
    static let minConfidence: Float = 0.35

    static let classes: [Int: (label: String, name: String)] = [
        0: ("person", "Pedestrian"), 1: ("bicycle", "Bicycle"), 2: ("car", "Car"), 3: ("motorcycle", "Motorcycle"),
        5: ("bus", "Bus"), 7: ("truck", "Truck"), 9: ("traffic light", "Traffic light"), 10: ("fire hydrant", "Fire hydrant"),
        11: ("stop sign", "Stop sign"), 12: ("parking meter", "Parking meter"), 13: ("bench", "Bench"), 16: ("dog", "Dog"),
        25: ("umbrella", "Umbrella"), 28: ("suitcase", "Suitcase"), 56: ("chair", "Chair"), 58: ("potted plant", "Potted plant"),
    ]

    struct Detection: Sendable {
        let obstacles: [Obstacle]
        let milliseconds: Double
    }

    enum DetectorError: LocalizedError {
        case missingModel
        case badOutput

        var errorDescription: String? {
            switch self {
            case .missingModel: "The YOLO model isn't in the app: run python app/export_yolo.py first, then rebuild"
            case .badOutput: "Unexpected YOLO output format"
            }
        }
    }

    private let queue = DispatchQueue(label: "navaid.yolo")
    private var request: VNCoreMLRequest?

    func detect(_ image: CGImage) async throws -> Detection {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try self.run(VNImageRequestHandler(cgImage: image, options: [:])))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    // Process live iPhone camera frames synchronously on the calling queue.
    func detectNow(_ pixelBuffer: CVPixelBuffer) throws -> Detection {
        try queue.sync { try run(VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up, options: [:])) }
    }

    private func run(_ handler: VNImageRequestHandler) throws -> Detection {
        let start = Date()
        let request = try loadRequest()
        try handler.perform([request])
        guard let output = (request.results?.first as? VNCoreMLFeatureValueObservation)?.featureValue.multiArrayValue
        else { throw DetectorError.badOutput }
        return Detection(obstacles: Self.parse(output), milliseconds: Date().timeIntervalSince(start) * 1000)
    }

    private func loadRequest() throws -> VNCoreMLRequest {
        if let request { return request }
        guard let url = Bundle.main.url(forResource: Self.modelName, withExtension: "mlmodelc") else {
            throw DetectorError.missingModel
        }
        let config = MLModelConfiguration()
        config.computeUnits = .all          // Use the neural engine when available.
        let model = try VNCoreMLModel(for: MLModel(contentsOf: url, configuration: config))
        let request = VNCoreMLRequest(model: model)
        // Resize the full image to 640×640; output coordinates divided by 640 are normalized to the source image.
        request.imageCropAndScaleOption = .scaleFill
        self.request = request
        return request
    }

    // YOLO26 outputs [1, 300, 6]: x1, y1, x2, y2 (relative to 640×640), confidence, and class ID.
    static func parse(_ output: MLMultiArray) -> [Obstacle] {
        guard output.shape.count == 3, output.shape[2].intValue == 6 else { return [] }
        func value(_ row: Int, _ column: Int) -> Double {
            output[[0, NSNumber(value: row), NSNumber(value: column)]].doubleValue
        }
        var obstacles: [Obstacle] = []
        for row in 0..<output.shape[1].intValue {
            let score = Float(value(row, 4))
            guard score >= minConfidence, let kind = classes[Int(value(row, 5))] else { continue }
            let x1 = max(0, value(row, 0) / inputSize), y1 = max(0, value(row, 1) / inputSize)
            let x2 = min(1, value(row, 2) / inputSize), y2 = min(1, value(row, 3) / inputSize)
            guard x2 > x1, y2 > y1 else { continue }
            obstacles.append(Obstacle(
                label: kind.label,
                name: kind.name,
                confidence: score,
                box: CGRect(x: x1, y: y1, width: x2 - x1, height: y2 - y1)
            ))
        }
        return obstacles.sorted { $0.area > $1.area }
    }
}
