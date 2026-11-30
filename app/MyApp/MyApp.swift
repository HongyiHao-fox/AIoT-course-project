import SwiftUI

@main struct MyApp: App {
    init() {
        // 一启动就创建中转站和蓝牙：App 被系统在后台叫醒时也能马上恢复连接
        _ = Bridge.shared
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
