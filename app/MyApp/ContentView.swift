import SwiftUI

struct ContentView: View {
    @ObservedObject private var bridge = Bridge.shared
    @AppStorage(Bridge.serverURLKey) private var serverURL = ""
    @AppStorage(Bridge.tokenKey) private var token = ""
    @AppStorage(Bridge.simulateKey) private var simulate = false
    @AppStorage(Bridge.locationSourceKey) private var locationSource = "phone"
    @State private var testDestination = ""

    var body: some View {
        NavigationStack {
            Form {
                DeviceSection(ble: bridge.ble)

                Section {
                    Picker("位置来源", selection: $locationSource) {
                        Text("iPhone GPS").tag("phone")
                        Text("ESP32 GPS").tag("esp32")
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: locationSource) { _, source in bridge.setLocationSource(phone: source == "phone") }
                    if locationSource == "phone" {
                        LocationRow(location: bridge.location)
                    }
                } header: {
                    Text("位置")
                } footer: {
                    Text("真 iPhone：只用真实 GPS（和 Apple 地图一样，锁屏后也继续）。模拟器：用模拟器的位置，在 Features > Location 设置，或运行 app/simulate_walk.sh。")
                }

                Section {
                    Toggle("模拟 ESP32 按键和录音", isOn: $simulate)
                        .onChange(of: simulate) { _, on in bridge.setSimulation(on) }
                    if bridge.simulating {
                        Button("模拟按键：重新发送录音") { bridge.resendSimulatedRecording() }
                    }
                } footer: {
                    Text("没有 ESP32 时打开：App 假装 ESP32 的按键被按下，并发送测试录音（\"Take me to the Butler Library\"）。")
                }

                Section("导航") {
                    LabeledContent("GPS", value: bridge.lastGPS)
                    LabeledContent("听到", value: bridge.heard)
                    LabeledContent("目的地", value: bridge.destination)
                    LabeledContent("指令", value: bridge.instruction)
                }

                Section {
                    TextField("http://127.0.0.1:8000", text: $serverURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityLabel("服务器地址")
                    SecureField("设备密码（没有设置可以留空）", text: $token)
                        .accessibilityLabel("设备密码")
                    Button("测试连接") { bridge.checkCloud() }
                    LabeledContent("状态", value: bridge.cloudStatus)
                } header: {
                    Text("云端")
                } footer: {
                    Text("模拟器：http://127.0.0.1:8000。真 iPhone：电脑的局域网 IP，例如 http://10.206.13.1:8000。")
                }

                Section {
                    TextField("输入目的地", text: $testDestination)
                        .accessibilityLabel("测试目的地")
                    Button("发送") {
                        let text = testDestination.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !text.isEmpty { bridge.sendTestDestination(text) }
                    }
                } header: {
                    Text("测试")
                } footer: {
                    Text("正常使用时目的地来自 ESP32 的麦克风。这里只在没有录音时测试用。")
                }

                Section("记录") {
                    if bridge.log.isEmpty {
                        Text("还没有记录").foregroundStyle(.secondary)
                    }
                    ForEach(bridge.log.reversed()) { entry in
                        Text(entry.text)
                            .font(.footnote.monospaced())
                    }
                }
            }
            .navigationTitle("NavAid")
        }
    }
}

/// iPhone 定位状态
private struct LocationRow: View {
    @ObservedObject var location: LocationProvider

    var body: some View {
        LabeledContent("定位", value: location.status)
    }
}

/// 蓝牙状态（单独一个视图，才能跟着 BLEManager 的变化刷新）
private struct DeviceSection: View {
    @ObservedObject var ble: BLEManager

    var body: some View {
        Section("ESP32") {
            HStack {
                Image(systemName: ble.isReady ? "checkmark.circle.fill" : "antenna.radiowaves.left.and.right")
                    .foregroundStyle(ble.isReady ? .green : .orange)
                    .accessibilityHidden(true)
                Text(ble.status)
            }
            Button("重新连接") { ble.reconnect() }
        }
    }
}

#Preview {
    ContentView()
}
