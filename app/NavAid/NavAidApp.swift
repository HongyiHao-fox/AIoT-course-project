import SwiftUI

@main struct NavAidApp: App {
    init() {
        _ = Bridge.shared
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
