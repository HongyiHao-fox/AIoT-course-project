import AVFoundation
import Combine
import SwiftUI

nonisolated final class PhoneCamera: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    var onResult: (@Sendable (ObstacleDetector.Detection) -> Void)?
    var onError: (@Sendable (String) -> Void)?

    private let queue = DispatchQueue(label: "navaid.phone-camera")
    private let detector = ObstacleDetector()
    private var configured = false

    func start() {
        queue.async {
            do {
                if !self.configured {
                    try self.configure()
                    self.configured = true
                }
                self.session.startRunning()
            } catch {
                self.onError?(error.localizedDescription)
            }
        }
    }

    func stop() {
        queue.async { self.session.stopRunning() }
    }

    private func configure() throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.sessionPreset = .vga640x480
        guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
            throw CameraError.noCamera
        }
        let input = try AVCaptureDeviceInput(device: camera)
        guard session.canAddInput(input) else { throw CameraError.noCamera }
        session.addInput(input)

        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        // 识别比拍摄慢：来不及处理的画面直接丢掉，永远识别最新的一帧
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else { throw CameraError.noCamera }
        session.addOutput(output)
        if let connection = output.connection(with: .video), connection.isVideoRotationAngleSupported(90) {
            connection.videoRotationAngle = 90  // 竖着拿手机
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        do {
            onResult?(try detector.detectNow(pixelBuffer))
        } catch {
            onError?(error.localizedDescription)
        }
    }

    enum CameraError: LocalizedError {
        case noCamera

        var errorDescription: String? { "Rear camera not found" }
    }
}

final class PhoneCameraModel: ObservableObject {
    @Published private(set) var obstacles: [Obstacle] = []
    @Published private(set) var stats = "Opening camera…"
    @Published private(set) var message: String?

    let camera = PhoneCamera()
    private var lastResultTime: Date?
    private var lastSentToESP32 = Date.distantPast

    init() {
        camera.onResult = { [weak self] result in
            guard let self else { return }
            Task { @MainActor in self.show(result) }
        }
        camera.onError = { [weak self] text in
            guard let self else { return }
            Task { @MainActor in self.message = text }
        }
    }

    func start() {
        if LocationProvider.isSimulator {
            message = "The simulator has no camera. Test on an iPhone"
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            camera.start()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                Task { @MainActor in
                    if granted {
                        self.camera.start()
                    } else {
                        self.message = "Camera permission denied: Settings > NavAid > Camera"
                    }
                }
            }
        default:
            message = "Camera permission denied: Settings > NavAid > Camera"
        }
    }

    func stop() {
        camera.stop()
    }

    private func show(_ result: ObstacleDetector.Detection) {
        obstacles = result.obstacles
        let now = Date()
        let fps = lastResultTime.map { 1 / max(now.timeIntervalSince($0), 0.001) } ?? 0
        lastResultTime = now
        stats = String(format: "Detection %.0f ms per frame, about %.0f fps", result.milliseconds, fps)
        // 连着 ESP32 时也把结果发过去，但最多一秒一次，不占满蓝牙
        if now.timeIntervalSince(lastSentToESP32) >= 1 {
            lastSentToESP32 = now
            Bridge.shared.sendObstaclesToDevice(result.obstacles)
        }
    }
}

struct PhoneCameraView: View {
    @StateObject private var model = PhoneCameraModel()
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if let message = model.message {
                        Text(message).foregroundStyle(.secondary)
                    } else {
                        ZStack {
                            CameraPreview(session: model.camera.session)
                            ObstacleBoxes(obstacles: model.obstacles)
                        }
                        .aspectRatio(3.0 / 4.0, contentMode: .fit)
                        .listRowInsets(EdgeInsets())
                        .accessibilityHidden(true)
                    }
                } footer: {
                    if model.message == nil {
                        Text(model.stats)
                    }
                }

                Section("What it sees") {
                    if model.obstacles.isEmpty {
                        Text("No obstacles detected").foregroundStyle(.secondary)
                    }
                    ForEach(model.obstacles.prefix(6)) { obstacle in
                        LabeledContent(
                            obstacle.name,
                            value: "\(obstacle.positionName) · \(Int(obstacle.confidence * 100))%"
                        )
                    }
                }
            }
            .navigationTitle("iPhone Camera Detection")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .onAppear { model.start() }
        .onDisappear { model.stop() }
    }
}

private struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = session
        // 填满 3:4 的框，和识别用的画面一致，红框才能对齐
        view.previewLayer.videoGravity = .resizeAspectFill
        return view
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {}

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

        override func layoutSubviews() {
            super.layoutSubviews()
            if let connection = previewLayer.connection, connection.isVideoRotationAngleSupported(90),
               connection.videoRotationAngle != 90 {
                connection.videoRotationAngle = 90
            }
        }
    }
}
