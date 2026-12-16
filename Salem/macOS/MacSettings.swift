import AppKit
import SwiftUI

/// Settings in its own window (⌘,), a tab for each of the iPhone's screens with the same forms (plan D30). Sources stay
/// in the sidebar; About is in the app menu (`AboutPanel`).
struct MacSettings: View {
    @AppStorage(Accent.key) private var accent = Accent.red
    @AppStorage(Tab.key) private var tab = Tab.playback
    @AppStorage(MacWindow.menuBarKey) private var showsInMenuBar = true

    enum Tab: String {
        case playback, sync, visualizer, appearance

        /// The tab shown, remembered; a notice about Wi-Fi Only opens Sync (`RootView`).
        static let key = "settings.tab"
    }

    var body: some View {
        TabView(selection: $tab) {
            SwiftUI.Tab("Playback", systemImage: "play.circle", value: Tab.playback) { PlaybackSettings() }
            SwiftUI.Tab("Sync", systemImage: "arrow.triangle.2.circlepath", value: Tab.sync) { SyncSettings() }
            SwiftUI.Tab("Visualizer", systemImage: "waveform", value: Tab.visualizer) { VisualizerSettings() }
            SwiftUI.Tab("Appearance", systemImage: "paintpalette", value: Tab.appearance) {
                Form {
                    LabeledContent("Accent Color") { AccentPicker(accent: $accent).frame(width: 320) }
                    Toggle("Show in Menu Bar", isOn: $showsInMenuBar)
                    AppIconSection()
                }
            }
        }
        .formStyle(.grouped)
        .frame(width: 520, height: 480)
        .tint(accent.color)
    }
}

/// The app menu's About Salem: the system's panel, with the links of iOS's Settings › About and the acknowledgements
/// in its credits.
@MainActor
enum AboutPanel {
    static func show() {
        let credits = NSMutableAttributedString()
        let body: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize), .foregroundColor: NSColor.labelColor,
        ]
        for (title, url) in SettingsLinks.all {
            credits.append(NSAttributedString(string: title, attributes: body.merging([.link: url]) { $1 }))
            credits.append(NSAttributedString(string: "   ", attributes: body))
        }
        for notice in Acknowledgements.notices {
            credits.append(
                NSAttributedString(
                    string: "\n\n\(notice.name)\n",
                    attributes: body.merging([.font: NSFont.boldSystemFont(ofSize: NSFont.smallSystemFontSize)]) {
                        $1
                    }))
            credits.append(
                NSAttributedString(
                    string: notice.license,
                    attributes: body.merging([.foregroundColor: NSColor.secondaryLabelColor]) { $1 }))
        }
        NSApplication.shared.orderFrontStandardAboutPanel(options: [.credits: credits])
        NSApplication.shared.activate()
    }
}
