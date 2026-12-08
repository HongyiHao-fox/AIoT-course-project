import AVFoundation

final class SpeechEngine: NSObject, AVSpeechSynthesizerDelegate {
    nonisolated static let sampleRate = 8000.0
    // Use an American English voice for both ESP32 PCM and iPhone speech.
    nonisolated static let language = "en-US"

    // Called when an iPhone utterance finishes or is stopped; the token comes from speakOnPhone.
    var onPhoneDone: ((Int) -> Void)?

    private let renderer = AVSpeechSynthesizer()
    private let phoneVoice = AVSpeechSynthesizer()
    private var cache: [String: Data] = [:]
    private var sessionReady = false
    // Retain the utterance until its callback completes so its address cannot be reused prematurely.
    private var phoneTokens: [ObjectIdentifier: (utterance: AVSpeechUtterance, token: Int)] = [:]

    override init() {
        super.init()
        phoneVoice.delegate = self
    }

    static var voice: AVSpeechSynthesisVoice? {
        AVSpeechSynthesisVoice(language: language)
    }

    // Convert text to 8 kHz, 16-bit, mono, little-endian PCM for the ESP32 speaker.
    func pcm(for text: String) async -> Data? {
        if let cached = cache[text] { return cached }
        guard let pcm = await Self.render(Self.utterance(text), with: renderer) else { return nil }
        if cache.count >= 50 { cache.removeAll() }
        cache[text] = pcm
        return pcm
    }

    func speakOnPhone(_ text: String, token: Int) {
        #if os(iOS)
        if !sessionReady {
            // Remain audible when the mute switch is on and lower other audio during speech.
            try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.duckOthers])
            sessionReady = true
        }
        #endif
        let utterance = Self.utterance(text)
        phoneTokens[ObjectIdentifier(utterance)] = (utterance, token)
        phoneVoice.speak(utterance)
    }

    func stopPhone() {
        phoneVoice.stopSpeaking(at: .immediate)
    }

    static func utterance(_ text: String) -> AVSpeechUtterance {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice
        return utterance
    }

    private func phoneFinished(_ id: ObjectIdentifier) {
        guard let entry = phoneTokens.removeValue(forKey: id) else { return }
        onPhoneDone?(entry.token)
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in self.phoneFinished(id) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in self.phoneFinished(id) }
    }

    nonisolated private static func render(
        _ utterance: AVSpeechUtterance,
        with synthesizer: AVSpeechSynthesizer
    ) async -> Data? {
        let collector = PCMCollector()
        return await withCheckedContinuation { continuation in
            collector.onFinish = { continuation.resume(returning: $0) }
            synthesizer.write(utterance) { buffer in
                guard let buffer = buffer as? AVAudioPCMBuffer else { return }
                collector.add(buffer)
            }
            // If the synthesizer never signals completion, use the audio received after 15 seconds.
            DispatchQueue.global().asyncAfter(deadline: .now() + 15) { collector.finish() }
        }
    }
}

nonisolated private final class PCMCollector: @unchecked Sendable {
    var onFinish: ((Data?) -> Void)?
    private let lock = NSLock()
    private var buffers: [AVAudioPCMBuffer] = []
    private var finished = false

    // A zero-length buffer indicates synthesis is complete.
    func add(_ buffer: AVAudioPCMBuffer) {
        if buffer.frameLength == 0 {
            finish()
            return
        }
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { return }
        copy.frameLength = buffer.frameLength
        let source = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: buffer.audioBufferList))
        let target = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for (from, to) in zip(source, target) {
            if let src = from.mData, let dst = to.mData {
                memcpy(dst, src, Int(min(from.mDataByteSize, to.mDataByteSize)))
            }
        }
        lock.lock()
        if !finished { buffers.append(copy) }
        lock.unlock()
    }

    func finish() {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let collected = buffers
        buffers = []
        lock.unlock()
        onFinish?(Self.convert(collected))
    }

    static func convert(_ buffers: [AVAudioPCMBuffer]) -> Data? {
        guard let first = buffers.first,
              let output = AVAudioFormat(
                  commonFormat: .pcmFormatInt16, sampleRate: SpeechEngine.sampleRate, channels: 1, interleaved: true
              ),
              let converter = AVAudioConverter(from: first.format, to: output) else { return nil }
        let inputFrames = buffers.reduce(0) { $0 + Double($1.frameLength) }
        let capacity = AVAudioFrameCount(inputFrames * SpeechEngine.sampleRate / first.format.sampleRate) + 4096
        guard let result = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { return nil }
        var index = 0
        var error: NSError?
        let status = converter.convert(to: result, error: &error) { _, inputStatus in
            guard index < buffers.count else {
                inputStatus.pointee = .endOfStream
                return nil
            }
            inputStatus.pointee = .haveData
            index += 1
            return buffers[index - 1]
        }
        guard status != .error, result.frameLength > 0, let samples = result.int16ChannelData else { return nil }
        return Data(bytes: samples[0], count: Int(result.frameLength) * 2)
    }
}
