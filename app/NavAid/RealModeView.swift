import AVFoundation
import SwiftUI
import UIKit

/// The main screen: two large buttons to reconnect the ESP32 and record a destination.
/// Settings, including Test Mode, are behind the gear icon.
struct RealModeView: View {
    @ObservedObject private var bridge = Bridge.shared
    @ObservedObject private var ble = Bridge.shared.ble
    @AppStorage(Bridge.googleKeyKey) private var googleKey = ""
    @State private var showSettings = SettingsView.opensAtLaunch
    @State private var feedback = RealModeFeedback()

    var body: some View {
        VStack(spacing: 12) {
            BigArea(
                title: "Reconnect",
                detail: ble.status,
                systemImage: "antenna.radiowaves.left.and.right",
                tint: ble.isReady ? .green : .orange,
                hint: "Disconnects and searches for the ESP32 again",
                action: reconnect
            )
            BigArea(
                title: "Say Destination",
                detail: recordDetail,
                systemImage: "mic.fill",
                tint: .blue,
                hint: "The ESP32 records for 5 seconds. Start speaking when the phone vibrates",
                action: record
            )
        }
        .padding()
        .navigationTitle("Real Mode")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { SettingsButton(isPresented: $showSettings) }
        .sheet(isPresented: $showSettings, onDismiss: {
            // Settings may have been closed while Test Mode was open; always return to Real Mode.
            bridge.enter(.real)
            bridge.checkNavigation()
        }) { SettingsView() }
        .onAppear { bridge.checkNavigation() }
        .onChange(of: ble.isReady) { _, ready in feedback.connection(ready) }
        .onChange(of: bridge.recordingStatus) { old, new in feedback.recording(from: old, to: new) }
    }

    private var recordDetail: String {
        if let status = bridge.recordingStatus { return status }
        // Without an API key, destination recording cannot find places; show the problem on the button.
        if googleKey.trimmingCharacters(in: .whitespaces).isEmpty { return bridge.navStatus }
        return bridge.instruction == "—" ? "Tap, then say where you want to go" : bridge.instruction
    }

    private func reconnect() {
        feedback.reconnecting()
        ble.reconnect()
    }

    private func record() {
        guard ble.isReady else {
            feedback.fail("ESP32 not connected. Tap the top half to reconnect")
            return
        }
        guard bridge.recordingStatus == nil else {
            feedback.fail("Already recording")
            return
        }
        feedback.tap()
        bridge.requestRecording()
    }
}

private struct BigArea: View {
    let title: String
    let detail: String
    let systemImage: String
    let tint: Color
    let hint: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: 16) {
                Image(systemName: systemImage)
                    .font(.system(size: 56, weight: .semibold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.largeTitle.bold())
                Text(detail)
                    .font(.title3)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(4)
                    .minimumScaleFactor(0.7)
            }
            .padding()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 28).fill(tint.opacity(0.15)))
            .overlay(RoundedRectangle(cornerRadius: 28).strokeBorder(tint, lineWidth: 3))
            .contentShape(RoundedRectangle(cornerRadius: 28))
        }
        .buttonStyle(.plain)
        // Keep the button enabled so VoiceOver users can hear why the action is unavailable.
        .accessibilityLabel(title)
        .accessibilityValue(detail)
        .accessibilityHint(hint)
    }
}

/// Provides haptic and iPhone speech feedback; let VoiceOver speak when enabled to avoid overlapping audio.
final class RealModeFeedback {
    private let voice = AVSpeechSynthesizer()
    private var reconnectTapped = Date.distantPast
    // While the ESP32 records, use haptics only so iPhone speech is not recorded by the microphone.
    private var micOpen = false

    func tap() {
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
    }

    func fail(_ text: String) {
        UINotificationFeedbackGenerator().notificationOccurred(.error)
        say(text)
    }

    func reconnecting() {
        reconnectTapped = Date()
        tap()
        say("Reconnecting")
    }

    func connection(_ ready: Bool) {
        if ready {
            UINotificationFeedbackGenerator().notificationOccurred(.success)
            say("ESP32 connected")
        } else if Date().timeIntervalSince(reconnectTapped) > 2 {
            // Reconnect briefly disconnects first; ignore that disconnect.
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            say("ESP32 disconnected")
        }
    }

    func recording(from old: String?, to new: String?) {
        micOpen = new == Bridge.recordingActive
        switch (old, new) {
        case (Bridge.recordingWaiting, Bridge.recordingActive):
            // Recording started; use a strong haptic to indicate that the user can speak.
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        case (Bridge.recordingActive, Bridge.recordingReceiving):
            // Recording finished after five seconds.
            tap()
        case (Bridge.recordingWaiting, nil):
            fail("Recording didn't start. Try again")
        case (Bridge.recordingActive, nil):
            fail("No recording received. Try again")
        default:
            break
        }
    }

    private func say(_ text: String) {
        guard !micOpen else { return }
        if UIAccessibility.isVoiceOverRunning {
            UIAccessibility.post(notification: .announcement, argument: text)
            return
        }
        // Match SpeechEngine behavior: remain audible when the mute switch is on.
        try? AVAudioSession.sharedInstance().setCategory(.playback, options: [.duckOthers])
        voice.stopSpeaking(at: .immediate)
        voice.speak(SpeechEngine.utterance(text))
    }
}
