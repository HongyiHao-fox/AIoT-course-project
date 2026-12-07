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
                Button("结束导航", role: .destructive) { bridge.endNavigation() }
            }

            CameraSection(bridge: bridge)

            Section {
                DeviceStatusRow(ble: bridge.ble)
                LocationRow(location: bridge.location)
                LabeledContent("导航", value: !bridge.usesPhoneNavigation && serverURL.isEmpty ? "还没填服务器地址（右上角设置）" : bridge.cloudStatus)
            } header: {
                Text("状态")
            } footer: {
                Text("真实模式只用真的 ESP32 和 iPhone 的真实 GPS，不使用模拟位置。")
            }

            Section("导航") {
                LabeledContent("听到", value: bridge.heard)
                LabeledContent("目的地", value: bridge.destination)
                LabeledContent("GPS", value: bridge.lastGPS)
            }

            Section {
                DisclosureGroup("记录") {
                    LogList(bridge: bridge)
                }
            }
        }
        .navigationTitle("真实模式")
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
            Text("导航指令")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Text(bridge.instruction == "—" ? "按「说目的地」或 ESP32 上的按键，说出目的地" : bridge.instruction)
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
        Button(ble.chosenID == nil ? "选择 ESP32" : "换一台 ESP32") { showPicker = true }
            .sheet(isPresented: $showPicker) { DevicePickerView(ble: ble) }
    }
}
