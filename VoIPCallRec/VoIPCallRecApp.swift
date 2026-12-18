import SwiftUI

@main
struct VoIPCallRecApp: App {
    init() {
        _ = VoIPCallManager.shared
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .preferredColorScheme(.dark)
        }
    }
}
