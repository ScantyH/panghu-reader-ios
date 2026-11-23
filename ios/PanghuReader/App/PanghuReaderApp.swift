import SwiftUI

@main
struct PanghuReaderApp: App {
    @StateObject private var session = Session()
    @AppStorage("app.appearance") private var appearance = "system"

    private var colorScheme: ColorScheme? {
        switch appearance {
        case "light": return .light
        case "dark": return .dark
        default: return nil
        }
    }

    var body: some Scene {
        WindowGroup {
            Group {
                if session.signedIn, session.localMode {
                    LocalMainView()
                } else if session.signedIn, session.client != nil {
                    MainTabView()
                } else {
                    LoginView()
                }
            }
            .environmentObject(session)
            .preferredColorScheme(colorScheme)
            .task { await session.refreshUserInfo() }
            .onReceive(NotificationCenter.default.publisher(for: .panghuNeedsLogin)) { _ in
                session.signOut()
            }
        }
    }
}
