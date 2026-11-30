import SwiftUI

@main
struct SalemApp: App {
    @UIApplicationDelegateAdaptor private var appDelegate: AppDelegate
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            LibraryView()
                .environment(appDelegate)
        }
        .onChange(of: scenePhase, initial: true) { _, phase in
            switch phase {
            // On launch and on every return to the foreground: files may have been copied in meanwhile.
            case .active: appDelegate.scanDocuments()
            // The app may be killed from here without notice: save the second (plan D10).
            case .background: appDelegate.player?.save()
            default: break
            }
        }
    }
}
