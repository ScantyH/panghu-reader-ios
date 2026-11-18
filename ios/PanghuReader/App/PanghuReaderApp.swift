import SwiftUI

@main
struct PanghuReaderApp: App {
    @StateObject private var state = AppState()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(state)
                .preferredColorScheme(nil)
        }
    }
}
