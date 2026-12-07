import SwiftUI

struct RealModeView: View {
    @ObservedObject private var bridge = Bridge.shared
    @AppStorage(Bridge.serverURLKey) private var serverURL = ""
    @State private var showSettings = false

    var body: some View {
        List {
            Section {
                InstructionCard(bridge: bridge)
                RecordButton(bridge: bridge)
                Button("End Navigation", role: .destructive) { bridge.endNavigation() }
            }

            CameraSection(bridge: bridge)

            Section {
                DeviceStatusRow(ble: bridge.ble)
                LocationRow(location: bridge.location)
                LabeledContent("Navigation", value: !bridge.usesPhoneNavigation && serverURL.isEmpty ? "Server address not set (Settings, top right)" : bridge.cloudStatus)
            } header: {
                Text("Status")
            } footer: {
                Text("Real Mode uses only the real ESP32 and the iPhone's real GPS. Simulated locations are not accepted.")
            }

            Section("Navigation") {
                LabeledContent("Heard", value: bridge.heard)
                LabeledContent("Destination", value: bridge.destination)
                LabeledContent("GPS", value: bridge.lastGPS)
            }

            Section {
                DisclosureGroup("Log") {
                    LogList(bridge: bridge)
                }
            }
        }
        .navigationTitle("Real Mode")
        .toolbar { SettingsButton(isPresented: $showSettings) }
        .sheet(isPresented: $showSettings) { SettingsView() }
        .onAppear {
            bridge.enter(.real)
            bridge.checkCloud()
        }
        .onDisappear { bridge.leaveMode() }
    }
}

private struct InstructionCard: View {
    @ObservedObject var bridge: Bridge

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Navigation Instruction")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text(bridge.instruction == "—" ? "Tap \"Say Destination\" or press the button on the ESP32, then say where you want to go" : bridge.instruction)
                .font(.title2.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }
}

private struct DeviceStatusRow: View {
    @ObservedObject var ble: BLEManager
    @State private var showPicker = false

    var body: some View {
        HStack {
            Image(systemName: ble.isReady ? "checkmark.circle.fill" : "exclamationmark.circle")
                .foregroundStyle(ble.isReady ? .green : .orange)
                .accessibilityHidden(true)
            LabeledContent("ESP32", value: ble.status)
        }
        HandOverButtons(ble: ble)
        Button(ble.chosenID == nil ? "Choose ESP32" : "Switch ESP32") { showPicker = true }
            .sheet(isPresented: $showPicker) { DevicePickerView(ble: ble) }
    }
}
