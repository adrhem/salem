import SwiftUI

/// The app's tabs, with the player docked above the tab bar while something is queued.
struct RootView: View {
    @Environment(AppDelegate.self) private var app
    @AppStorage(Accent.key) private var accent = Accent.red
    @State private var showsNowPlaying = false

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

/// Where music comes from. Until sync (Phase 4), only how to copy it in by hand.
struct SourcesView: View {
    var body: some View {
        List {
            Section {
                VStack(spacing: 10) {
                    Image(systemName: "externaldrive.fill").font(.largeTitle).foregroundStyle(.tint)
                    Text("Your Music Lives Here").font(.title3.bold())
                    Text(
                        "Salem plays your own FLAC, ALAC and AAC files, fully offline. Every folder becomes a playlist. Syncing from your own server is coming."
                    )
                    .foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.vertical)
            }
            Section("Copy Files Directly") {
                Label {
                    Text("Copy with Finder")
                    Text(
                        "Connect your iPhone to a Mac, open it in Finder, choose Files › Salem, and drag music folders in."
                    )
                } icon: {
                    Image(systemName: "laptopcomputer")
                }
                Label {
                    Text("On My iPhone")
                    Text("Drop folders into the Salem folder in the Files app.")
                } icon: {
                    Image(systemName: "folder")
                }
            }
        }
        .navigationTitle("Sources")
    }
}
