import SwiftUI

@main
struct SalemApp: App {
    @UIApplicationDelegateAdaptor private var appDelegate: AppDelegate
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            Text("Salem")
        }
        // On launch and on every return to the foreground: files may have been copied in meanwhile.
        .onChange(of: scenePhase, initial: true) { _, phase in
            if phase == .active { appDelegate.scanDocuments() }
        }
    }
}
