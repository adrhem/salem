import SwiftUI

@main
struct SalemApp: App {
    @UIApplicationDelegateAdaptor private var appDelegate: AppDelegate

    var body: some Scene {
        WindowGroup {
            Text("Salem")
        }
    }
}
