import SalemPlayback
import SwiftUI

/// The app's tabs, with the player docked above the tab bar while something is queued.
struct RootView: View {
    @Environment(AppDelegate.self) private var app
    @AppStorage(Accent.key) private var accent = Accent.red
    @State private var showsNowPlaying = false

    var body: some View {
        @Bindable var app = app
        TabView(selection: $app.tab) {
            Tab("Library", systemImage: "music.note.square.stack", value: .library) { LibraryView() }
            Tab("Sources", systemImage: "externaldrive", value: .sources) { NavigationStack { SourcesView() } }
            Tab("Settings", systemImage: "gear", value: .settings) { NavigationStack { SettingsView() } }
        }
        .menuOrder(.fixed)  // New Playlist… first even in a menu that opens upward (iOS flips those by default)
        .tabBarMinimizeBehavior(.onScrollDown)  // the tabs shrink to one while scrolling down, back on scrolling up
        .tabViewBottomAccessory(isEnabled: app.player?.queue?.current != nil) {
            if let player = app.player {
                MiniPlayer(player: player) { showsNowPlaying = true }
            }
        }
        .sheet(isPresented: $showsNowPlaying) {
            NowPlayingView()
                .menuOrder(.fixed)
                .tint(accent.color)
                .presentationDragIndicator(.visible)  // the grabber: swipe down to close
        }
        // "New Playlist…" from any "Add to Playlist" menu; Now Playing, a sheet over this, has its own.
        .newPlaylistAlert(isActive: !showsNowPlaying)
        .fetchFailureBanner()
        .tint(accent.color)
    }
}

enum AppTab: Hashable {
    case library, sources, settings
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

extension View {
    /// Says for a few seconds, at the top, why a track couldn't be downloaded to play (plan D25). Once per screen that
    /// can show it: Now Playing, a sheet, covers the tabs.
    func fetchFailureBanner() -> some View {
        modifier(FetchFailureBanner())
    }

    /// The name alert for "New Playlist…" in an "Add to Playlist" menu, once per screen that can show one: an alert
    /// can't show over a sheet presented above its view.
    func newPlaylistAlert(isActive: Bool = true) -> some View {
        modifier(NewPlaylistAlert(isActive: isActive))
    }
}

private struct NewPlaylistAlert: ViewModifier {
    let isActive: Bool
    @Environment(AppDelegate.self) private var app
    /// What it adds: kept here, since `addingToNewPlaylist` is cleared as the alert closes.
    @State private var adding: Addition?

    func body(content: Content) -> some View {
        content
            .nameAlert(
                "New Playlist", button: "Create",
                isPresented: Binding {
                    isActive && app.addingToNewPlaylist != nil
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
    }
}

private struct FetchFailureBanner: ViewModifier {
    @Environment(AppDelegate.self) private var app
    @State private var shown: PlaybackController.FetchFailure?

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if let shown {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(Self.title(shown)).font(.subheadline.weight(.semibold))
                            Text(shown.reason).font(.subheadline).foregroundStyle(.secondary)
                        }
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .glassEffect(.regular, in: .rect(cornerRadius: 20))
                    .padding(.horizontal)
                    .onTapGesture { self.shown = nil }
                    .accessibilityElement(children: .combine)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.spring, value: shown)
            .onChange(of: app.player?.fetchFailure) { _, failure in
                shown = failure
                if let failure {
                    AccessibilityNotification.Announcement("\(Self.title(failure)). \(failure.reason)").post()
                }
            }
            .task(id: shown?.id) {
                guard shown != nil, (try? await Task.sleep(for: .seconds(4))) != nil else { return }
                shown = nil
            }
    }

    private static func title(_ failure: PlaybackController.FetchFailure) -> String {
        failure.title.map { "Couldn't play \u{201C}\($0)\u{201D}" } ?? "Couldn't play the track"
    }
}
