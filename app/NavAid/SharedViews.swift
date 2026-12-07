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
            Button(ble.chosenID == nil ? "选择设备" : "换一台设备（现在：\(ble.chosenName ?? "")）") { showPicker = true }
        } header: {
            Text("ESP32")
        } footer: {
            if !ble.isReady {
                Text("App 只连接按 docs/ble_protocol.md 广播 NavAid 蓝牙服务的 ESP32。不用在 iPhone 的蓝牙设置里配对。")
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
            Button("连接 ESP32") { ble.resume() }
        } else {
            Button("断开（让给队友用）") { ble.release() }
            if !ble.isReady {
                Button("重新连接") { ble.reconnect() }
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
                            Text("正在搜索附近的 ESP32…").foregroundStyle(.secondary)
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
                                    Text("信号\(device.signal)（\(device.rssi) dBm）")
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if device.id == ble.chosenID {
                                    Image(systemName: "checkmark").foregroundStyle(.tint)
                                }
                            }
                        }
                        .accessibilityLabel("\(device.name)，信号\(device.signal)\(device.id == ble.chosenID ? "，已选择" : "")")
                    }
                } header: {
                    Text("附近的设备")
                } footer: {
                    Text("把你自己的 ESP32 拿到手机旁边，信号最强的通常就是它。选好以后，这台 iPhone 只会自动连接这一块，不会连到队友的板子上。")
                }

                if ble.chosenID != nil {
                    Section {
                        Button("忘记这台设备", role: .destructive) { ble.forget() }
                    }
                }
            }
            .navigationTitle("选择 ESP32")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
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
        LabeledContent("定位", value: location.status)
    }
}

struct NavigationInfoSection: View {
    @ObservedObject var bridge: Bridge

    var body: some View {
        Section("导航") {
            LabeledContent("GPS", value: bridge.lastGPS)
            LabeledContent("听到", value: bridge.heard)
            LabeledContent("目的地", value: bridge.destination)
            LabeledContent("指令", value: bridge.instruction)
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
                Text("没有发现障碍物").foregroundStyle(.secondary)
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
            Text("摄像头 · 障碍物")
        } footer: {
            Text("ESP32 的 160×120 视频通过蓝牙传到 iPhone，在手机上用 YOLO 逐帧识别，结果发回 ESP32。颜色不对时到设置里打开「交换颜色字节」。")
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
            Label(bridge.recordingStatus ?? "说目的地", systemImage: "mic.fill")
        }
        .disabled(!ble.isReady || bridge.recordingStatus != nil)
        .accessibilityHint("让 ESP32 录 5 秒，说出要去的地方")
    }
}

struct LogList: View {
    @ObservedObject var bridge: Bridge

    var body: some View {
        if bridge.log.isEmpty {
            Text("还没有记录").foregroundStyle(.secondary)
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
                    Picker("导航方式", selection: $navigationMode) {
                        Text("iPhone + Google").tag("phone")
                        Text("云端服务器").tag("cloud")
                    }
                    .pickerStyle(.segmented)
                    .onChange(of: navigationMode) { _, _ in bridge.checkCloud() }
                    if navigationMode == "phone" {
                        SecureField("Google API 密钥", text: $googleKey)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .accessibilityLabel("Google API 密钥")
                            .onChange(of: googleKey) { _, _ in bridge.checkCloud() }
                    }
                    LabeledContent("状态", value: bridge.cloudStatus)
                } header: {
                    Text("导航")
                } footer: {
                    Text(navigationMode == "phone"
                         ? "iPhone 直接调用 Google Places 和 Routes，不需要服务器。密钥只存在这台手机上。请在 Google Cloud 里把密钥限制为这两个 API 和 iOS App（com.hongyihao.navaid），并设置每日配额。"
                         : "使用你们自己的云端服务器（server/app.py）。")
                }

                if navigationMode == "cloud" {
                    Section {
                        TextField("点这里填服务器地址（必填）", text: $serverURL)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .accessibilityLabel("服务器地址")
                        SecureField("设备密码（没有设置可以留空）", text: $token)
                            .accessibilityLabel("设备密码")
                        Button("测试连接") { bridge.checkCloud() }
                    } header: {
                        Text("云端")
                    } footer: {
                        Text("模拟器：http://127.0.0.1:8000。真 iPhone：电脑的局域网 IP，例如 http://10.206.13.1:8000；部署到云上以后填 https:// 开头的网址。")
                    }
                }

                Section {
                    Toggle("也在 iPhone 上播放", isOn: $speakOnPhone)
                } header: {
                    Text("路线语音")
                } footer: {
                    Text("路线指令会合成语音发给 ESP32 的扬声器（需要固件支持）。打开这个开关，iPhone 或耳机也同时播放。")
                }

                Section {
                    Toggle("交换颜色字节", isOn: $swapColorBytes)
                } header: {
                    Text("ESP32 视频")
                } footer: {
                    Text("用红色和蓝色的物体对着 ESP32 摄像头：颜色颠倒或花屏时打开，下一帧生效。")
                }
            }
            .navigationTitle("设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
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
            Label("设置", systemImage: "gearshape")
        }
    }
}
