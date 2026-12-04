import AVFoundation

final class SpeechEngine {
    nonisolated static let sampleRate = 8000.0
    static let language = "zh-CN"

    private let renderer = AVSpeechSynthesizer()
    private let phoneVoice = AVSpeechSynthesizer()
    private var cache: [String: Data] = [:]
    private var sessionReady = false

    // 文字 → 8 kHz、16 位、单声道、小端 PCM（发给 ESP32 扬声器）
    func pcm(for text: String) async -> Data? {
        if let cached = cache[text] { return cached }
        guard let pcm = await Self.render(Self.utterance(text), with: renderer) else { return nil }
        if cache.count >= 50 { cache.removeAll() }
        cache[text] = pcm
        return pcm
    }

    func speakOnPhone(_ text: String) {
        #if os(iOS)
        if !sessionReady {
            // 静音键打开时也要能听到；播报时把别的声音调小
            try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.duckOthers])
            sessionReady = true
        }
        #endif
        phoneVoice.speak(Self.utterance(text))
    }

    private static func utterance(_ text: String) -> AVSpeechUtterance {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: language)
        return utterance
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
            // 合成器偶尔不发结束信号：15 秒后用已经收到的部分
            DispatchQueue.global().asyncAfter(deadline: .now() + 15) { collector.finish() }
        }
    }
}

nonisolated private final class PCMCollector: @unchecked Sendable {
    var onFinish: ((Data?) -> Void)?
    private let lock = NSLock()
    private var buffers: [AVAudioPCMBuffer] = []
    private var finished = false

    // 长度为 0 的缓冲表示合成结束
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
