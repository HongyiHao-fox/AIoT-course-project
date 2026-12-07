import AVFoundation
import Foundation

func languageTests(fixture: WalkFixture, spoken: [String]) async {
    section("场景 5：送进 TTS 的文字和 en-US 配置")
    expectEqual(SpeechEngine.language, "en-US", "SpeechEngine 的语言（发给 ESP32 的 PCM、iPhone 上播放都用它）")
    expectEqual(GoogleMapsClient(apiKey: "test").language, "en-US", "本机导航向 Google 请求英文指令")
    let utterance = SpeechEngine.utterance("In 20 meters, turn left.")
    expectEqual(utterance.voice?.language, "en-US", "合成用的声音是 en-US（\(utterance.voice?.name ?? "没有")）")
    check(SpeechEngine.voice != nil, "这台 Mac 上有 en-US 声音")

    let engine = SpeechEngine()
    let pcm = await engine.pcm(for: "In 20 meters, turn left.")
    let seconds = Double(pcm?.count ?? 0) / (2 * SpeechEngine.sampleRate)
    check(seconds > 0.8 && seconds < 6, String(format: "用 en-US 声音真的合成出 8 kHz PCM：%.2f 秒", seconds))
    if let pcm {
        let stream = SpeakerStream.encode(pcm, id: SpeakerStream.clipID(sequence: 1, kind: .route), sampleRate: Int(SpeechEngine.sampleRate))
        expectEqual(stream.count, SpeakerStream.headerBytes + pcm.count - pcm.count % 2, "打包成 SPEAKER 片段")
    }

    let visual = Array(ObstacleAlerter.phrases.values).sorted()
    expectEqual(visual, ["Bicycle ahead.", "Car ahead.", "Pedestrian ahead."], "YOLO 提醒的三句话")
    let all = Set(spoken + visual)
    let chinese = all.filter(containsCJK)
    expectEqual(chinese.sorted(), [], "所有送进 TTS 的句子都没有中文（共 \(all.count) 句）")
    print("  本次测试里送进 TTS 的句子：")
    for text in all.sorted() { print("    · \(text)") }
}
