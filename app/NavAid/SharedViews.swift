import SwiftUI

// 两个模式共用的界面部件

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
                Text("The app only connects to an ESP32 advertising the NavAid Bluetooth service described in docs/ble_protocol.md. You don't need to pair it in the iPhone's Bluetooth settings.")
            }
        }
        .sheet(isPresented: $showPicker) { DevicePickerView(ble: ble) }
    }
}

// 一块 ESP32 同时只能连一台手机：断开后不自动重连，队友的手机才能连上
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

struct NavigationInfoSection: View {
    @ObservedObject var bridge: Bridge

    var body: some View {
        Section("Navigation") {
            LabeledContent("GPS", value: bridge.lastGPS)
            LabeledContent("Heard", value: bridge.heard)
            LabeledContent("Destination", value: bridge.destination)
            LabeledContent("Instruction", value: bridge.instruction)
        }
    }
}

struct CameraSection: View {
    @ObservedObject var bridge: Bridge

    var body: some View {
        Section {
            if let image = bridge.cameraImage {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .overlay { ObstacleBoxes(obstacles: bridge.obstacles) }
                    .accessibilityHidden(true)
            }
            if bridge.cameraImage != nil && bridge.obstacles.isEmpty {
                Text("No obstacles detected").foregroundStyle(.secondary)
            }
            ForEach(bridge.obstacles.prefix(5)) { obstacle in
                LabeledContent(
                    obstacle.name,
                    value: "\(obstacle.positionName) · \(Int(obstacle.confidence * 100))%"
                )
            }
            Text(bridge.cameraStatus)
                .font(.footnote)
                .foregroundStyle(.secondary)
        } header: {
            Text("Camera · Obstacles")
        } footer: {
            Text("The ESP32's 160×120 video is streamed to the iPhone over Bluetooth, and YOLO detects obstacles frame by frame on the phone; the results are sent back to the ESP32. If the colors look wrong, turn on \"Swap color bytes\" in Settings.")
        }
    }
}

struct ObstacleBoxes: View {
    let obstacles: [Obstacle]

    var body: some View {
        GeometryReader { geometry in
            ForEach(obstacles) { obstacle in
                let rect = CGRect(
                    x: obstacle.box.minX * geometry.size.width,
                    y: obstacle.box.minY * geometry.size.height,
                    width: obstacle.box.width * geometry.size.width,
                    height: obstacle.box.height * geometry.size.height
                )
                ZStack(alignment: .topLeading) {
                    Rectangle().stroke(Color.red, lineWidth: 2)
                    Text(obstacle.name)
                        .font(.caption2.bold())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 3)
                        .background(Color.red)
                }
                .frame(width: rect.width, height: rect.height)
                .position(x: rect.midX, y: rect.midY)
            }
        }
    }
}

/// 「说目的地」：请 ESP32 录音，和按 ESP32 上的录音键一样
struct RecordButton: View {
    @ObservedObject var bridge: Bridge
    @ObservedObject var ble: BLEManager

    init(bridge: Bridge) {
        self.bridge = bridge
        ble = bridge.ble
    }

    var body: some View {
        Button {
            bridge.requestRecording()
        } label: {
            Label(bridge.recordingStatus ?? "Say Destination", systemImage: "mic.fill")
        }
        .disabled(!ble.isReady || bridge.recordingStatus != nil)
        .accessibilityHint("Has the ESP32 record for 5 seconds so you can say where you want to go")
    }
}

struct LogList: View {
    @ObservedObject var bridge: Bridge

    var body: some View {
        if bridge.log.isEmpty {
            Text("No log entries yet").foregroundStyle(.secondary)
        }
        ForEach(bridge.log.reversed()) { entry in
            Text(entry.text)
                .font(.footnote.monospaced())
        }
    }
}

struct SettingsView: View {
    @ObservedObject private var bridge = Bridge.shared
    @AppStorage(Bridge.serverURLKey) private var serverURL = ""
    @AppStorage(Bridge.tokenKey) private var token = ""
    @AppStorage(Bridge.swapColorBytesKey) private var swapColorBytes = false
    @AppStorage(Bridge.speakOnPhoneKey) private var speakOnPhone = true
    @AppStorage(Bridge.navigationModeKey) private var navigationMode = "phone"
    @AppStorage(Bridge.googleKeyKey) private var googleKey = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Navigation Method", selection: $navigationMode) {
                        Text("iPhone + Google").tag("phone")
                        Text("Cloud Server").tag("cloud")
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: navigationMode) { _, _ in bridge.checkCloud() }
                    if navigationMode == "phone" {
                        SecureField("Google API Key", text: $googleKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .accessibilityLabel("Google API Key")
                            .onChange(of: googleKey) { _, _ in bridge.checkCloud() }
                    }
                    LabeledContent("Status", value: bridge.cloudStatus)
                } header: {
                    Text("Navigation")
                } footer: {
                    Text(navigationMode == "phone"
                         ? "The iPhone calls Google Places and Routes directly, so no server is needed. The key is stored only on this phone. In Google Cloud, restrict the key to these two APIs and to the iOS app (com.hongyihao.navaid), and set a daily quota."
                         : "Uses your own cloud server (server/app.py).")
                }

                if navigationMode == "cloud" {
                    Section {
                        TextField("Tap here to enter the server address (required)", text: $serverURL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .accessibilityLabel("Server address")
                        SecureField("Device password (leave blank if not set)", text: $token)
                            .accessibilityLabel("Device password")
                        Button("Test Connection") { bridge.checkCloud() }
                    } header: {
                        Text("Cloud")
                    } footer: {
                        Text("Simulator: http://127.0.0.1:8000. Real iPhone: your computer's local network IP, e.g. http://10.206.13.1:8000. After deploying to the cloud, enter the https:// URL.")
                    }
                }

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
                    Text("Point red and blue objects at the ESP32 camera: turn this on if the colors are reversed or the picture is garbled. It takes effect on the next frame.")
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
