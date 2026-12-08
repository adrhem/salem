import SalemPlayback
import SalemSync
import SwiftUI

/// The app's tabs, with the player docked above the tab bar while something is queued.
struct RootView: View {
    @Environment(AppDelegate.self) private var app
    @AppStorage(Accent.key) private var accent = Accent.red
    @State private var navigation = Navigation()
    @State private var showsNowPlaying = false

    var body: some View {
        TabView(selection: $navigation.tab) {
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
        .noticeBanner(isActive: !showsNowPlaying)  // Now Playing, a sheet over this, has its own
        .onChange(of: navigation.showsSyncSettings) { _, shows in
            if shows { (navigation.tab, showsNowPlaying) = (.settings, false) }
        }
        .environment(navigation)
        .tint(accent.color)
    }
}

enum AppTab: Hashable {
    case library, sources, settings
}

/// What a window shows: its tab and the screens open in it. One per window, since iPadOS opens several (plan D30).
@Observable
final class Navigation {
    var tab = AppTab.library
    /// The Library tab's screens: Now Playing opens an album or artist there (`show`).
    var libraryPath = NavigationPath()
    /// Settings › Sync is open: a notice that Download on Wi-Fi Only kept a track from playing opens it.
    var showsSyncSettings = false

    /// Opens an album or folder (a `PlaylistSource`) or an `Artist` in the Library tab, over what's open there.
    func show(_ destination: some Hashable) {
        tab = .library
        libraryPath.append(destination)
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

extension View {
    /// Says for a few seconds, at the top, why a track asked for couldn't play (plan D25): its download failed, or
    /// it's out of reach. Once per screen that can show it: Now Playing, a sheet, covers the tabs.
    func noticeBanner(isActive: Bool = true) -> some View {
        modifier(NoticeBanner(isActive: isActive))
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

private struct NoticeBanner: ViewModifier {
    let isActive: Bool
    @Environment(AppDelegate.self) private var app
    @Environment(Navigation.self) private var navigation
    @State private var shown: PlaybackController.Notice?

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if let shown {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(shown.title).font(.subheadline.weight(.semibold))
                            if !shown.detail.isEmpty {
                                Text(shown.detail).font(.subheadline).foregroundStyle(.secondary)
                            }
                        }
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .overlay(alignment: .trailing) {
                        if opensSettings { Image(systemName: "chevron.right").foregroundStyle(.tertiary) }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .glassEffect(.regular, in: .rect(cornerRadius: 20))
                    .padding(.horizontal)
                    .onTapGesture {
                        if opensSettings { navigation.showsSyncSettings = true }
                        self.shown = nil
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(opensSettings ? .isButton : [])
                    .accessibilityHint(opensSettings ? "Opens Sync settings." : "")
                    .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.spring, value: shown)
            .onChange(of: app.player?.notice) { _, notice in
                guard isActive else { return }  // shown, and announced, once
                shown = notice
                if let notice { AccessibilityNotification.Announcement("\(notice.title). \(notice.detail)").post() }
            }
            .task(id: shown?.id) {
                guard shown != nil, (try? await Task.sleep(for: .seconds(4))) != nil else { return }
                shown = nil
            }
    }

    /// Download on Wi-Fi Only kept the track from playing: a tap opens the setting, in Settings › Sync.
    private var opensSettings: Bool { shown?.error as? OnDemandError == .wifiOnly }
}
