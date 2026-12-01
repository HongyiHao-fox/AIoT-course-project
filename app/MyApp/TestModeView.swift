import SwiftUI

struct TestModeView: View {
    @ObservedObject private var bridge = Bridge.shared
    @AppStorage(Bridge.locationSourceKey) private var locationSource = "phone"
    @State private var testDestination = ""
    @State private var showSettings = false

    var body: some View {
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
                Text("测试模式也接受模拟位置：模拟器里用 Features > Location 或 app/simulate_walk.sh；真 iPhone 上可以用 Xcode 底部的定位按钮。")
            }

            Section {
                Toggle(
                    "模拟 ESP32 按键和录音",
                    isOn: Binding(get: { bridge.simulating }, set: { bridge.setSimulation($0) })
                )
                if bridge.simulating {
                    Button("模拟按键：重新发送录音") { bridge.resendSimulatedRecording() }
                    Button("模拟拍照：发送测试图片") { bridge.sendSimulatedImage() }
                }
            } footer: {
                Text("没有 ESP32 时打开：App 假装 ESP32 的按键被按下并发送测试录音（\"Take me to the Butler Library\"），再发送一张测试街景图片。真的 ESP32 一连上就会自动关掉。")
            }

            CameraSection(bridge: bridge)

            NavigationInfoSection(bridge: bridge)

            Section {
                LabeledContent("状态", value: bridge.cloudStatus)
                Button("测试连接") { bridge.checkCloud() }
            } header: {
                Text("云端")
            } footer: {
                Text("服务器地址和密码在右上角的设置里。")
            }

            Section {
                TextField("输入目的地", text: $testDestination)
                    .accessibilityLabel("测试目的地")
                Button("发送") {
                    let text = testDestination.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty { bridge.sendTestDestination(text) }
                }
            } header: {
                Text("手动输入目的地")
            } footer: {
                Text("正常使用时目的地来自 ESP32 的麦克风，这里只在测试时用。")
            }

            Section("记录") {
                LogList(bridge: bridge)
            }
        }
        .navigationTitle("测试模式")
        .toolbar { SettingsButton(isPresented: $showSettings) }
        .sheet(isPresented: $showSettings) { SettingsView() }
        .onAppear { bridge.enter(.test) }
        .onDisappear { bridge.leaveMode() }
    }
}
