import SwiftUI

@main
struct PanghuReaderApp: App {
    @StateObject private var session = Session()

    var body: some Scene {
        WindowGroup {
            Group {
                if session.signedIn, session.client != nil {
                    MainTabView()
                } else {
                    LoginView()
                }
            }
            .environmentObject(session)
            .task { await session.refreshUserInfo() }
        }
    }
}
