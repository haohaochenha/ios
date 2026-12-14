import SwiftUI

@main
struct WatchControliOSApp: App {
    @StateObject private var controller = WatchController()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(controller)
                .environmentObject(controller.link)
        }
        .onChange(of: scenePhase) { phase in
            switch phase {
            case .active:
                controller.start()
            case .background:
                controller.stop()
            default:
                break
            }
        }
    }
}
