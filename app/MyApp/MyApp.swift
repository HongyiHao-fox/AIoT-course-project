import SwiftUI

@main struct MyApp: App {
    init() {
        _ = Bridge.shared
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
