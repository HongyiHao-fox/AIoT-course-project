import AVFoundation
import Foundation

func languageTests(fixture: WalkFixture, spoken: [String]) async {
    section("Scenario 5: text sent to TTS and the en-US settings")
    expectEqual(SpeechEngine.language, "en-US", "SpeechEngine language (used for the ESP32's PCM and for iPhone playback)")
    expectEqual(GoogleMapsClient(apiKey: "test").language, "en-US", "on-device navigation asks Google for English instructions")
    let utterance = SpeechEngine.utterance("In 20 meters, turn left.")
    expectEqual(utterance.voice?.language, "en-US", "the synthesis voice is en-US (\(utterance.voice?.name ?? "none"))")
    check(SpeechEngine.voice != nil, "this Mac has an en-US voice")

    let engine = SpeechEngine()
    let pcm = await engine.pcm(for: "In 20 meters, turn left.")
    let seconds = Double(pcm?.count ?? 0) / (2 * SpeechEngine.sampleRate)
    check(seconds > 0.8 && seconds < 6, String(format: "the en-US voice really synthesized 8 kHz PCM: %.2f s", seconds))
    if let pcm {
        let stream = SpeakerStream.encode(pcm, id: SpeakerStream.clipID(sequence: 1, kind: .route), sampleRate: Int(SpeechEngine.sampleRate))
        expectEqual(stream.count, SpeakerStream.headerBytes + pcm.count - pcm.count % 2, "packed into a SPEAKER clip")
    }

    let visual = Array(ObstacleAlerter.phrases.values).sorted()
    expectEqual(visual, ["Bicycle ahead.", "Car ahead.", "Pedestrian ahead."], "the three YOLO alert sentences")
    let all = Set(spoken + visual)
    let nonEnglish = all.filter(containsCJK)
    expectEqual(nonEnglish.sorted(), [], "no sentence sent to TTS contains CJK characters (\(all.count) sentences)")
    print("  Sentences sent to TTS in this run:")
    for text in all.sorted() { print("    · \(text)") }
}
