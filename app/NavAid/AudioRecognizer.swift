import Foundation
@preconcurrency import Speech

// Transcribe WAV recordings from the ESP32 into English text.
protocol Transcriber {
    func transcribe(wav: Data) async throws -> String
}

enum TranscribeError: LocalizedError {
    case notAllowed, unavailable, timedOut

    var errorDescription: String? {
        switch self {
        case .notAllowed: "Speech recognition permission denied. Open iPhone Settings → NavAid and turn on Speech Recognition."
        case .unavailable: "This iPhone can't recognize English (en-US) right now"
        case .timedOut: "Speech recognition timed out"
        }
    }
}

// Use Apple's en-US speech recognition; run offline when supported, otherwise use Apple's servers.
final class AppleTranscriber: Transcriber {
    nonisolated static let timeoutSeconds = 30.0

    func transcribe(wav: Data) async throws -> String {
        guard await Self.authorized() else { throw TranscribeError.notAllowed }
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: SpeechEngine.language)),
              recognizer.isAvailable else { throw TranscribeError.unavailable }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("esp32-\(UUID().uuidString).wav")
        try wav.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.shouldReportPartialResults = false
        request.requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition
        return try await Self.recognize(request, with: recognizer)
    }

    nonisolated private static func authorized() async -> Bool {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0 == .authorized) }
            }
        default:
            return false
        }
    }

    nonisolated private static func recognize(
        _ request: SFSpeechURLRecognitionRequest,
        with recognizer: SFSpeechRecognizer
    ) async throws -> String {
        let once = Once()
        return try await withCheckedThrowingContinuation { continuation in
            let task = recognizer.recognitionTask(with: request) { result, error in
                if let result, result.isFinal {
                    let text = result.bestTranscription.formattedString
                    once.run { continuation.resume(returning: text) }
                } else if let error {
                    // Treat no speech in the recording (kAFAssistantErrorDomain 1110) as unrecognized, not as an error.
                    let nsError = error as NSError
                    let noSpeech = nsError.domain == "kAFAssistantErrorDomain" && nsError.code == 1110
                    once.run { noSpeech ? continuation.resume(returning: "") : continuation.resume(throwing: error) }
                }
            }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeoutSeconds) {
                once.run {
                    task.cancel()
                    continuation.resume(throwing: TranscribeError.timedOut)
                }
            }
        }
    }
}

// Recognition results, errors, and timeouts may all call back; use only the first.
nonisolated private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func run(_ body: () -> Void) {
        lock.lock()
        let first = !done
        done = true
        lock.unlock()
        if first { body() }
    }
}
