import SwiftUI

// Settings and the views it uses.

struct DeviceSection: View {
    @ObservedObject var ble: BLEManager
    @State private var showPicker = false

    var body: some View {
        Section {
            HStack {
                Image(systemName: ble.isReady ? "checkmark.circle.fill" : "antenna.radiowaves.left.and.right")
                    .foregroundStyle(ble.isReady ? .green : .orange)
                    .accessibilityHidden(true)
                Text(ble.status)
            }
            HandOverButtons(ble: ble)
            Button(ble.chosenID == nil ? "Choose Device" : "Switch Device (current: \(ble.chosenName ?? ""))") { showPicker = true }
        } header: {
            Text("ESP32")
        } footer: {
            if !ble.isReady {
                Text("The app only connects to an ESP32 advertising the NavAid Bluetooth service. You don't need to pair it in the iPhone's Bluetooth settings.")
            }
        }
        .sheet(isPresented: $showPicker) { DevicePickerView(ble: ble) }
    }
}

// An ESP32 connects to one phone at a time; it does not reconnect after release so a teammate can connect.
struct HandOverButtons: View {
    @ObservedObject var ble: BLEManager

    var body: some View {
        if ble.paused {
            Button("Connect ESP32") { ble.resume() }
        } else {
            Button("Disconnect (let a teammate use it)") { ble.release() }
            if !ble.isReady {
                Button("Reconnect") { ble.reconnect() }
            }
        }
    }
}

struct DevicePickerView: View {
    @ObservedObject var ble: BLEManager
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if ble.nearby.isEmpty {
                        HStack(spacing: 12) {
                            ProgressView()
                            Text("Searching for nearby ESP32 devices…").foregroundStyle(.secondary)
                        }
                    }
                    ForEach(ble.nearby.sorted { $0.rssi > $1.rssi }) { device in
                        Button {
                            ble.choose(device)
                            dismiss()
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(device.name).foregroundStyle(.primary)
                                    Text("Signal: \(device.signal) (\(device.rssi) dBm)")
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if device.id == ble.chosenID {
                                    Image(systemName: "checkmark").foregroundStyle(.tint)
                                }
                            }
                        }
                        .accessibilityLabel("\(device.name), signal \(device.signal)\(device.id == ble.chosenID ? ", selected" : "")")
                    }
                } header: {
                    Text("Nearby Devices")
                } footer: {
                    Text("Hold your own ESP32 next to the phone; the one with the strongest signal is usually yours. Once you choose one, this iPhone will only auto-connect to that board and never to a teammate's.")
                }

                if ble.chosenID != nil {
                    Section {
                        Button("Forget This Device", role: .destructive) { ble.forget() }
                    }
                }
            }
            .navigationTitle("Choose ESP32")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear { ble.startBrowsing() }
            .onDisappear { ble.stopBrowsing() }
        }
    }
}

struct LocationRow: View {
    @ObservedObject var location: LocationProvider

    var body: some View {
        LabeledContent("Location", value: location.status)
    }
}

struct SettingsView: View {
    @ObservedObject private var bridge = Bridge.shared
    @AppStorage(Bridge.swapColorBytesKey) private var swapColorBytes = false
    @AppStorage(Bridge.speakOnPhoneKey) private var speakOnPhone = true
    @AppStorage(Bridge.googleKeyKey) private var googleKey = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("Google API Key", text: $googleKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityLabel("Google API Key")
                        .onChange(of: googleKey) { _, _ in bridge.checkNavigation() }
                    LabeledContent("Status", value: bridge.navStatus)
                    LocationRow(location: bridge.location)
                    Button("End Navigation", role: .destructive) { bridge.endNavigation() }
                } header: {
                    Text("Navigation")
                } footer: {
                    Text("The iPhone calls Google Places and Routes directly, so no server is needed. The key is stored only on this phone. In Google Cloud, restrict the key to these two APIs and to the iOS app (com.hongyihao.navaid), and set a daily quota.")
                }

                DeviceSection(ble: bridge.ble)

                Section {
                    Toggle("Also play on iPhone", isOn: $speakOnPhone)
                } header: {
                    Text("Route Speech")
                } footer: {
                    Text("Route instructions are synthesized as speech and sent to the ESP32's speaker (requires firmware support). Turn this on to also play them on the iPhone or headphones.")
                }

                Section {
                    Toggle("Swap color bytes", isOn: $swapColorBytes)
                } header: {
                    Text("ESP32 Video")
                } footer: {
                    Text("Leave this off unless the ESP32 camera sends its color bytes in the opposite order. It takes effect on the next frame.")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

struct SettingsButton: View {
    @Binding var isPresented: Bool

    var body: some View {
        Button {
            isPresented = true
        } label: {
            Label("Settings", systemImage: "gearshape")
        }
    }
}
