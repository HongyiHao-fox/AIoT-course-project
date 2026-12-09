import SwiftUI

struct TestModeView: View {
    @ObservedObject private var bridge = Bridge.shared
    @State private var testDestination = ""
    @State private var testSpeech = "In 20 meters, turn left."
    // For simulator testing, launch with -openPhoneCamera YES to open the camera directly.
    @State private var showPhoneCamera = UserDefaults.standard.bool(forKey: "openPhoneCamera")

    var body: some View {
        Form {
            DeviceSection(ble: bridge.ble)

            Section {
                LocationRow(location: bridge.location)
            } header: {
                Text("Location")
            } footer: {
                Text("Test Mode also accepts locations simulated with Xcode's location button at the bottom; the main screen does not.")
            }

            SpeakerTestSection(bridge: bridge)

            Section {
                TextField("Text to speak", text: $testSpeech)
                Button("Speak") { bridge.speak(testSpeech) }
                    .disabled(testSpeech.trimmingCharacters(in: .whitespaces).isEmpty)
            } header: {
                Text("Route Speech")
            } footer: {
                Text("Synthesizes English (en-US) speech and sends it to the ESP32's speaker; if \"Also play on iPhone\" is on in Settings, the phone reads it too. During navigation, route instructions and warnings about pedestrians, bicycles and cars ahead are spoken automatically.")
            }

            CameraSection(bridge: bridge)

            Section {
                Button {
                    showPhoneCamera = true
                } label: {
                    Label("Open iPhone Camera Detection", systemImage: "camera.viewfinder")
                }
            } header: {
                Text("iPhone Camera")
            } footer: {
                Text("Detects pedestrians, vehicles and more in real time with the iPhone's rear camera, without the ESP32. Hold the phone upright.")
            }

            NavigationInfoSection(bridge: bridge)

            Section {
                LabeledContent("Status", value: bridge.navStatus)
                Button("Check") { bridge.checkNavigation() }
            } header: {
                Text("Navigation")
            } footer: {
                Text("The iPhone calls Google directly. The Google API key is in Settings at the top right.")
            }

            Section {
                RecordButton(bridge: bridge)
                TextField("Enter destination", text: $testDestination)
                    .accessibilityLabel("Test destination")
                Button("Send") {
                    let text = testDestination.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty { bridge.sendTestDestination(text) }
                }
                Button("End Navigation", role: .destructive) { bridge.endNavigation() }
            } header: {
                Text("Destination")
            } footer: {
                Text("\"Say Destination\" has the ESP32 record for 5 seconds, the same as pressing the button on the ESP32. Speak in English, e.g. \"Take me to the Butler Library\". Speech is recognized on the iPhone. The text field is for testing only.")
            }

            Section("Log") {
                LogList(bridge: bridge)
            }
        }
        .navigationTitle("Test Mode")
        // Use a sheet instead of full screen so Test Mode does not disappear and switch back to Real Mode.
        .sheet(isPresented: $showPhoneCamera) { PhoneCameraView() }
        .onAppear { bridge.enter(.test) }
        .onDisappear { bridge.enter(.real) }
    }
}

/// Speaker test: the ESP32 says "Go left" / "Go right". Only the ESP32 plays it, never the iPhone.
private struct SpeakerTestSection: View {
    let bridge: Bridge
    @ObservedObject var ble: BLEManager

    init(bridge: Bridge) {
        self.bridge = bridge
        ble = bridge.ble
    }

    var body: some View {
        Section {
            HStack(spacing: 12) {
                Button {
                    bridge.speakOnESP32("Go left.")
                } label: {
                    Label("Go Left", systemImage: "arrow.left")
                        .frame(maxWidth: .infinity)
                }
                Button {
                    bridge.speakOnESP32("Go right.")
                } label: {
                    Label("Go Right", systemImage: "arrow.right")
                        .frame(maxWidth: .infinity)
                }
            }
            // Two buttons in one row: without a bordered style, the whole row would act as one button.
            .buttonStyle(.bordered)
            .controlSize(.large)
            .disabled(!ble.isReady || !ble.hasSpeaker)
        } header: {
            Text("Speaker Test")
        } footer: {
            Text(!ble.isReady ? "Connect the ESP32 first."
                 : ble.hasSpeaker ? "The ESP32's speaker says \"Go left\" or \"Go right\". The iPhone stays silent."
                 : "This ESP32 firmware has no speaker characteristic.")
        }
    }
}
