import SwiftUI

// 两个模式共用的界面部件

struct DeviceSection: View {
    @ObservedObject var ble: BLEManager

    var body: some View {
        Section {
            HStack {
                Image(systemName: ble.isReady ? "checkmark.circle.fill" : "antenna.radiowaves.left.and.right")
                    .foregroundStyle(ble.isReady ? .green : .orange)
                    .accessibilityHidden(true)
                Text(ble.status)
            }
            Button("重新连接") { ble.reconnect() }
        } header: {
            Text("ESP32")
        } footer: {
            if !ble.isReady {
                Text("App 只连接按 docs/ble_protocol.md 广播 NavAid 蓝牙服务的 ESP32。不用在 iPhone 的蓝牙设置里配对。")
            }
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
            Text("ESP32 拍的照片通过蓝牙传到 iPhone，在手机上用 YOLO 识别，结果发回 ESP32。")
        }
    }
}

private struct ObstacleBoxes: View {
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
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("点这里填服务器地址（必填）", text: $serverURL)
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
                    Text("模拟器：http://127.0.0.1:8000。真 iPhone：电脑的局域网 IP，例如 http://10.206.13.1:8000；部署到云上以后填 https:// 开头的网址。")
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
