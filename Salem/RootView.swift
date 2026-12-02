import SwiftUI

/// The app's tabs, with the player docked above the tab bar while something is queued.
struct RootView: View {
    @Environment(AppDelegate.self) private var app
    @AppStorage(Accent.key) private var accent = Accent.red
    @State private var showsNowPlaying = false
    /// What the New Playlist alert adds: kept here, since `addingToNewPlaylist` is cleared as the alert closes.
    @State private var adding: Addition?

    var body: some View {
        TabView {
            Tab("Library", systemImage: "music.note.square.stack") { LibraryView() }
            Tab("Sources", systemImage: "externaldrive") { NavigationStack { SourcesView() } }
            Tab("Settings", systemImage: "gear") { NavigationStack { SettingsView() } }
        }
        .tabBarMinimizeBehavior(.onScrollDown)  // the tabs shrink to one while scrolling down, back on scrolling up
        .tabViewBottomAccessory(isEnabled: app.player?.queue?.current != nil) {
            if let player = app.player {
                MiniPlayer(player: player) { showsNowPlaying = true }
            }
        }
        .sheet(isPresented: $showsNowPlaying) {
            NowPlayingView()
                .tint(accent.color)
                .presentationDragIndicator(.visible)  // the grabber: swipe down to close
        }
        // "New Playlist…" from any "Add to Playlist" menu: one alert for all of them.
        .nameAlert(
            "New Playlist", button: "Create",
            isPresented: Binding {
                app.addingToNewPlaylist != nil
            } set: {
                if !$0 { app.addingToNewPlaylist = nil }
            }
        ) { name in
            let addition = adding
            Task { await app.createPlaylist(named: name, adding: addition) }
        }
        .onChange(of: app.addingToNewPlaylist) { _, new in
            if let new { adding = new }
        }
        .tint(accent.color)
    }
}

/// The one accent color, chosen in Settings. System colors, so each adapts to dark mode and Increase Contrast.
enum Accent: String, CaseIterable {
    case red, orange, yellow, green, teal, blue, indigo, purple

    static let key = "accentColor"

    var color: Color {
        switch self {
        case .red: .red
        case .orange: .orange
        case .yellow: .yellow
        case .green: .green
        case .teal: .teal
        case .blue: .blue
        case .indigo: .indigo
        case .purple: .purple
        }
    }
}
