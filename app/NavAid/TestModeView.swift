import SwiftUI

struct TestModeView: View {
    @ObservedObject private var bridge = Bridge.shared
    @AppStorage(Bridge.locationSourceKey) private var locationSource = "phone"
    @State private var testDestination = ""
    @State private var testSpeech = "In 20 meters, turn left."
    @State private var showSettings = false
    // 启动参数 -openPhoneCamera YES 直接打开（模拟器测试用）
    @State private var showPhoneCamera = UserDefaults.standard.bool(forKey: "openPhoneCamera")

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
                Text("测试模式也接受 Xcode 底部定位按钮模拟的位置；真实模式不接受。")
            }

            Section {
                TextField("要朗读的文字", text: $testSpeech)
                Button("朗读") { bridge.speak(testSpeech) }
                    .disabled(testSpeech.trimmingCharacters(in: .whitespaces).isEmpty)
            } header: {
                Text("路线语音")
            } footer: {
                Text("用英文（en-US）合成语音，发给 ESP32 的扬声器；设置里打开「也在 iPhone 上播放」时手机也会读。导航时路线指令和前方行人、自行车、汽车的提醒会自动朗读。")
            }

            CameraSection(bridge: bridge)

            Section {
                Button {
                    showPhoneCamera = true
                } label: {
                    Label("打开 iPhone 摄像头识别", systemImage: "camera.viewfinder")
                }
            } header: {
                Text("iPhone 摄像头")
            } footer: {
                Text("不用 ESP32，直接用 iPhone 的后置摄像头实时识别行人、车辆等。竖着拿手机。连着 ESP32 时，结果也会每秒发给它一次。")
            }

            NavigationInfoSection(bridge: bridge)

            Section {
                LabeledContent("状态", value: bridge.cloudStatus)
                Button("测试连接") { bridge.checkCloud() }
            } header: {
                Text("导航")
            } footer: {
                Text("导航方式（iPhone + Google 或云端服务器）、Google 密钥和服务器地址在右上角的设置里。")
            }

            Section {
                RecordButton(bridge: bridge)
                TextField("输入目的地", text: $testDestination)
                    .accessibilityLabel("测试目的地")
                Button("发送") {
                    let text = testDestination.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty { bridge.sendTestDestination(text) }
                }
                Button("结束导航", role: .destructive) { bridge.endNavigation() }
            } header: {
                Text("目的地")
            } footer: {
                Text("「说目的地」让 ESP32 录 5 秒，和按 ESP32 上的按键一样，用英文说，例如 \"Take me to the Butler Library\"。本机导航在 iPhone 上识别，云端模式由服务器识别。输入框只在测试时用。")
            }

            Section("记录") {
                LogList(bridge: bridge)
            }
        }
        .navigationTitle("测试模式")
        .toolbar { SettingsButton(isPresented: $showSettings) }
        .sheet(isPresented: $showSettings) { SettingsView() }
        // 用 sheet 而不是全屏：全屏会让测试模式页面"消失"，触发 leaveMode()
        .sheet(isPresented: $showPhoneCamera) { PhoneCameraView() }
        .onAppear { bridge.enter(.test) }
        .onDisappear { bridge.leaveMode() }
    }
}
