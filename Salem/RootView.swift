import SalemCore
import SalemLibrary
import SalemPlayback
import SalemSync
import SwiftUI

/// The app's tabs, with the player docked above the tab bar while something is queued. Where there's width, a sidebar
/// instead: the shelves and each playlist of the Playlists shelf are tabs of their own (plan D30). The Mac's window is
/// its own (`MacRoot`); what's presented over either lives here.
struct RootView: View {
    private var app: AppDelegate { .shared }
    @Environment(\.horizontalSizeClass) private var sizeClass
    #if os(macOS)
        @Environment(\.openSettings) private var openSettings
    #endif
    @AppStorage(.accentColor) private var accent = Accent.red
    @State private var navigation = Navigation()
    @State private var showsNowPlaying = false
    /// Now Playing opens full screen where there's width (an iPad), unless a sheet was chosen there, and as a sheet
    /// where there isn't (plan D30). Picked as it opens: a presentation can't change style while it shows.
    @State private var nowPlayingCovers = false
    @AppStorage(.nowPlayingFullScreen) private var prefersFullScreen = true
    /// Now Playing closed to open again in the other style (`resize`).
    @State private var resizing = false
    /// New Playlist in the sidebar: its alert lives here, since a section's action can't present one.
    @State private var namingPlaylist = false
    @AppStorage(.sidebarPlaylistOrder) private var playlistOrder = Data()
    /// A package opened in Salem, waiting to be confirmed; why one couldn't be imported.
    @State private var pendingImport: URL?
    @State private var importFailure: String?

    var body: some View {
        window
            .nameAlert("New Playlist", button: "Create", isPresented: $namingPlaylist) { name in
                Task { await app.createPlaylist(named: name) }
            }
            .onChange(of: isWide, initial: true) { _, wide in navigation.adapt(wide: wide) }
            .onChange(of: app.shelfPlaylists) {
                // A playlist deleted or taken off the shelf: its tab is gone, back to the shelf it was on.
                if case .playlist(let source) = navigation.tab,
                    !app.shelfPlaylists.contains(where: { $0.source == source })
                {
                    navigation.tab = .shelf(.playlists)
                }
            }
            .menuOrder(.fixed)  // New Playlist… first even in a menu that opens upward (iOS flips those by default)
            #if os(iOS)
                // The tabs shrink to one while scrolling down, back on scrolling up.
                .tabBarMinimizeBehavior(.onScrollDown)
                .tabViewBottomAccessory(isEnabled: app.player?.queue?.current != nil) {
                    if let player = app.player {
                        MiniPlayer(player: player) {
                            (nowPlayingCovers, showsNowPlaying) = (isWide && prefersFullScreen, true)
                        }
                    }
                }
                .sheet(isPresented: nowPlaying(fullScreen: false), onDismiss: reopen) {
                    NowPlayingView(resize: sheetResize)
                    .menuOrder(.fixed)
                    .tint(accent.color)
                    .presentationDragIndicator(.visible)  // the grabber: swipe down to close
                }
                .fullScreenCover(isPresented: nowPlaying(fullScreen: true), onDismiss: reopen) {
                    NowPlayingView(coversScreen: true) { resize() }
                    .menuOrder(.fixed)
                    .tint(accent.color)
                }
                // What an import took (the Mac shows it in a window of its own, `MacWindow.changes`).
                .sheet(
                    isPresented: Binding {
                        app.devices.shownChanges != nil
                    } set: {
                        if !$0 { app.devices.shownChanges = nil }
                    }
                ) {
                    if let changes = app.devices.shownChanges {
                        NavigationStack {
                            DevicesChangesView(changes: changes)
                            .toolbar {
                                Button("Done", systemImage: "checkmark", role: .confirm) {
                                    app.devices.shownChanges = nil
                                }
                            }
                        }
                        .tint(accent.color)
                    }
                }
            #endif
            // "New Playlist…" from any "Add to Playlist" menu; Now Playing, a sheet over this, has its own.
            .newPlaylistAlert(isActive: !showsNowPlaying)
            .noticeBanner(isActive: !showsNowPlaying)  // Now Playing, a sheet over this, has its own
            .onChange(of: navigation.showsSyncSettings) { _, shows in
                #if os(iOS)
                    if shows { (navigation.tab, showsNowPlaying) = (.settings, false) }
                #else
                    guard shows else { return }
                    navigation.showsSyncSettings = false
                    UserDefaults.salem.set(MacSettings.Tab.sync.rawValue, for: .settingsTab)
                    openSettings()
                #endif
            }
            // A .salem package opened in Salem, from AirDrop or Finder, is imported once confirmed (plan D31): it may come
            // from anyone, and it adds servers and changes rules. Music plays from `Received`.
            .onOpenURL { url in
                let type = url.pathExtension.lowercased()
                if type == SyncPackage.fileExtension {
                    pendingImport = url
                } else if audioFileExtensions.contains(type) {
                    app.opener.open(url)
                }
            }
            // A library window already open takes the file: otherwise the system opens a new window for it.
            .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
            .confirmationDialog(
                "Import \u{201C}\(pendingImport?.deletingPathExtension().lastPathComponent ?? "")\u{201D}?",
                isPresented: Binding {
                    pendingImport != nil
                } set: {
                    if !$0 { pendingImport = nil }
                },
                titleVisibility: .visible, presenting: pendingImport
            ) { url in
                Button("Import") {
                    Task {
                        do { try await app.devices.importPackage(at: url) } catch {
                            importFailure = message(for: error)
                        }
                        FileOpener.removeFromInbox(url)
                    }
                }
                Button("Cancel", role: .cancel) { FileOpener.removeFromInbox(url) }
            } message: { _ in
                Text("Its servers, playlists and plays join this library.")
            }
            .alert(
                "Couldn\u{2019}t Import",
                isPresented: Binding {
                    importFailure != nil
                } set: {
                    if !$0 { importFailure = nil }
                }
            ) {
            } message: {
                Text(importFailure ?? "")
            }
            .alert(
                "Couldn\u{2019}t Open \u{201C}\(app.opener.failure?.name ?? "")\u{201D}",
                isPresented: Binding {
                    app.opener.failure != nil
                } set: {
                    if !$0 { app.opener.failure = nil }
                }
            ) {
            } message: {
                Text(app.opener.failure?.message ?? "")
            }
            .alert(
                "Couldn\u{2019}t Save",
                isPresented: Binding {
                    app.actionFailure != nil
                } set: {
                    if !$0 { app.actionFailure = nil }
                }
            ) {
            } message: {
                Text(app.actionFailure ?? "")
            }
            // Search Library (⌘F) from Now Playing: the search is behind it.
            .onChange(of: navigation.pendingSearch) { _, pending in
                if pending != nil { showsNowPlaying = false }
            }
            .environment(navigation)
            .focusedSceneValue(navigation)  // for the menu bar's commands (`AppCommands`)
            .tint(accent.color)
    }

    /// The iPhone's tabs, or the iPad's sidebar; the Mac's own window (`MacRoot`).
    @ViewBuilder private var window: some View {
        #if os(iOS)
            TabView(selection: $navigation.tab) {
                if isWide {
                    // Loose tabs, not a section: with the sidebar hidden, the tab bar shows a section as one tab that
                    // opens its first.
                    ForEach(Shelf.allCases, id: \.self) { shelf in
                        Tab(value: AppTab.shelf(shelf)) {
                            LibraryView(tab: .shelf(shelf)) { LibraryHome(fixed: shelf) }
                        } label: {
                            Label {
                                Text(shelf.title)
                            } icon: {
                                Image(systemName: shelf.systemImage)
                            }
                        }
                    }
                    // Never empty, so New Playlist is there from the first launch: Most Played is always listed here,
                    // unlike on the shelf, where it waits for a first play (plan D23).
                    TabSection("Playlists") {
                        Tab("Most Played", systemImage: "chart.bar", value: AppTab.mostPlayed) {
                            LibraryView(tab: .mostPlayed) { MostPlayedView() }
                        }
                        .tabPlacement(.sidebarOnly)
                        ForEach(sidebarPlaylists) { playlist in
                            Tab(
                                playlist.title, systemImage: playlist.source.sidebarSymbol,
                                value: AppTab.playlist(playlist.source)
                            ) {
                                LibraryView(tab: .playlist(playlist.source)) { PlaylistScreen(source: playlist.source) }
                            }
                            .tabPlacement(.sidebarOnly)
                        }
                    }
                    .sectionActions {
                        Button("New Playlist", systemImage: "plus") { namingPlaylist = true }
                    }
                    // The section and each of its tabs: the Playlists shelf stands for them in the tab bar.
                    .tabPlacement(.sidebarOnly)
                } else {
                    Tab("Library", systemImage: "music.note.square.stack", value: .library) {
                        LibraryView(tab: .library) { LibraryHome() }
                    }
                }
                // In the sidebar, above the sections (iPadOS puts loose tabs first).
                Tab("Downloads", systemImage: "arrow.down.circle", value: .downloads) {
                    LibraryView(tab: .downloads) { DownloadsView() }
                }
                .badge(app.sync?.pendingDownloads ?? 0)
                Tab("Sources", systemImage: "externaldrive", value: .sources) {
                    NavigationStack(path: navigation.path(of: .sources)) { SourcesView() }
                }
                Tab("Settings", systemImage: "gear", value: .settings) { NavigationStack { SettingsView() } }
            }
            .tabViewStyle(.sidebarAdaptable)
        #else
            MacRoot(playlists: sidebarPlaylists, namingPlaylist: $namingPlaylist)
        #endif
    }

    /// Switches Now Playing between full screen and a sheet, and remembers it: it closes, and opens again in the
    /// other style once it's gone (`reopen`).
    private func resize() {
        prefersFullScreen = !nowPlayingCovers  // the style it isn't in, whatever was preferred as it opened
        (resizing, showsNowPlaying) = (true, false)
    }

    /// A sidebar where there's width; always on the Mac, whose size class is nil (plan D30).
    private var isWide: Bool { Platform.isMac || sizeClass == .regular }

    /// The sheet switches to full screen only where there's width for it.
    private var sheetResize: (() -> Void)? {
        guard isWide else { return nil }
        return { resize() }
    }

    private func reopen() {
        guard resizing else { return }
        (resizing, nowPlayingCovers, showsNowPlaying) = (false, prefersFullScreen, true)
    }

    private func nowPlaying(fullScreen: Bool) -> Binding<Bool> {
        Binding {
            showsNowPlaying && nowPlayingCovers == fullScreen
        } set: {
            showsNowPlaying = $0
        }
    }

    /// The Playlists shelf by name: a sidebar that reordered itself with every play would move under the pointer.
    /// The Playlists shelf in the order dragged in the Mac's sidebar; those never dragged after them, by name.
    private var sidebarPlaylists: [PlaylistSummary] {
        let order = (try? JSONDecoder().decode([PlaylistSource].self, from: playlistOrder)) ?? []
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: min)
        return app.shelfPlaylists.sorted {
            let (left, right) = (rank[$0.source] ?? .max, rank[$1.source] ?? .max)
            return left != right ? left < right : $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
    }
}

extension PlaylistSource {
    /// Its symbol in the sidebar: a custom playlist's, or a folder's.
    var sidebarSymbol: String {
        if case .folder = self { "folder" } else { "music.note.list" }
    }
}

enum AppTab: Hashable {
    /// The iPhone's Library, its shelves picked at the top.
    case library
    /// A shelf, Most Played, or a playlist of the Playlists shelf, in the sidebar.
    case shelf(Shelf)
    case mostPlayed
    case playlist(PlaylistSource)
    case downloads, sources, settings

    /// Whether it shows the library, where an album or artist opens.
    var isLibrary: Bool {
        switch self {
        case .library, .shelf, .mostPlayed, .playlist: true
        case .downloads, .sources, .settings: false
        }
    }
}

/// What a window shows: its tab and the screens open in each. One per window, since iPadOS opens several (plan D30).
@MainActor @Observable
final class Navigation {
    var tab = AppTab.library {
        didSet { if case .shelf(let shelf) = tab { self.shelf = shelf } }
    }
    /// The screens open in each tab of the library: Now Playing opens an album or artist there (`show`).
    var paths: [AppTab: NavigationPath] = [:]
    /// The shelf the iPhone's Library shows, picked there or last in the sidebar. This window's own; saved only for
    /// the next launch, so picking one in a window doesn't change another.
    var shelf = Shelf.remembered {
        didSet { Shelf.remembered = shelf }
    }
    /// Settings › Sync is open: a notice that Download on Wi-Fi Only kept a track from playing opens it.
    var showsSyncSettings = false
    /// File › Import Music… on the Mac: the file panel is open (`ImportsMusic`).
    var choosingMusic = false
    /// What "New Playlist…" in an "Add to Playlist" menu will add, while its name is asked (`NewPlaylistAlert`).
    var addingToNewPlaylist: Addition?
    /// Search Library (⌘F) waiting for this tab's top to show, which opens its search (`LibraryHome`): the tab may not
    /// have been built yet.
    var pendingSearch: AppTab?
    /// Tabs or a sidebar (`adapt`).
    private var wide = false

    /// Where the library's top is: the iPhone's Library, or the sidebar's shelf.
    private var libraryTop: AppTab { wide ? .shelf(shelf) : .library }

    func path(of tab: AppTab) -> Binding<NavigationPath> {
        Binding {
            self.paths[tab] ?? NavigationPath()
        } set: {
            self.paths[tab] = $0
        }
    }

    /// Opens an album or folder (a `PlaylistSource`) or an `Artist` over what's open in the library: in the tab
    /// showing, or else the iPhone's Library or the shelf it remembers.
    func show(_ destination: some Hashable) {
        if !tab.isLibrary { tab = libraryTop }
        paths[tab, default: NavigationPath()].append(destination)
    }

    /// Whether the tab showing has a screen to go back from.
    var canGoBack: Bool { paths[tab]?.isEmpty == false }

    /// Back (⌘[): the screen under the one showing.
    func back() {
        guard canGoBack else { return }
        paths[tab]?.removeLast()
    }

    /// Search Library: back to the top of the library, where its search is, and into it. A playlist of the sidebar
    /// has no library search: the shelf it remembers does.
    func search() {
        switch tab {
        case .library, .shelf: break
        case .mostPlayed, .playlist, .downloads, .sources, .settings: tab = libraryTop
        }
        paths[tab] = nil
        pendingSearch = tab
    }

    /// Moves between the tabs and the sidebar as the window's width changes (an iPad window resized, rotated or
    /// split), keeping what was open: the iPhone's Library becomes the shelf it showed, and back, even while Sources or
    /// Settings show.
    func adapt(wide: Bool) {
        guard wide != self.wide else { return }
        let from = libraryTop
        self.wide = wide
        switch tab {
        case .library, .shelf, .downloads, .sources, .settings:
            paths[libraryTop] = paths.removeValue(forKey: from)
            if tab == from { tab = libraryTop }
        case .mostPlayed, .playlist:
            // ponytail: the playlist's own screen only; a NavigationPath can't be prefixed, so what was pushed over it
            // is dropped. An array of typed routes would keep it.
            // Most Played's screen shows the period picked there, whatever this one says.
            let source: PlaylistSource =
                if case .playlist(let source) = tab { source } else { .mostPlayed(period: .month) }
            shelf = .playlists
            paths[tab] = nil
            (tab, paths[.library]) = (.library, NavigationPath([source]))
        }
    }
}

extension Shelf {
    /// The shelf a new window's Library starts on: the last one picked in any.
    fileprivate static var remembered: Shelf {
        get { UserDefaults.salem.string(for: .librarySection).flatMap(Shelf.init) ?? .playlists }
        set { UserDefaults.salem.set(newValue.rawValue, for: .librarySection) }
    }
}

/// The one accent color, chosen in Settings. System colors, so each adapts to dark mode and Increase Contrast.
enum Accent: String, CaseIterable {
    case red, orange, yellow, green, teal, blue, indigo, purple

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

    var title: LocalizedStringResource {
        switch self {
        case .red: "Red"
        case .orange: "Orange"
        case .yellow: "Yellow"
        case .green: "Green"
        case .teal: "Teal"
        case .blue: "Blue"
        case .indigo: "Indigo"
        case .purple: "Purple"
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
    private var app: AppDelegate { .shared }
    /// This window's: with two windows, only the one asked shows it.
    @Environment(Navigation.self) private var navigation
    /// What it adds: kept here, since `addingToNewPlaylist` is cleared as the alert closes.
    @State private var adding: Addition?

    func body(content: Content) -> some View {
        content
            .nameAlert(
                "New Playlist", button: "Create",
                isPresented: Binding {
                    isActive && navigation.addingToNewPlaylist != nil
                } set: {
                    if !$0 { navigation.addingToNewPlaylist = nil }
                }
            ) { name in
                let addition = adding
                Task { await app.createPlaylist(named: name, adding: addition) }
            }
            .onChange(of: navigation.addingToNewPlaylist) { _, new in
                if let new { adding = new }
            }
    }
}

private struct NoticeBanner: ViewModifier {
    let isActive: Bool
    @MainActor private static var announced: UUID?
    private var app: AppDelegate { .shared }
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
                guard isActive else { return }  // shown once per window
                shown = notice
                // Announced once, though every window shows it: the player is the app's.
                guard let notice, notice.id != Self.announced else { return }
                Self.announced = notice.id
                AccessibilityNotification.Announcement("\(notice.title). \(notice.detail)").post()
            }
            .task(id: shown?.id) {
                guard shown != nil, (try? await Task.sleep(for: .seconds(4))) != nil else { return }
                shown = nil
            }
    }

    /// Download on Wi-Fi Only kept the track from playing: a tap opens the setting, in Settings › Sync.
    private var opensSettings: Bool { shown?.error as? OnDemandError == .wifiOnly }
}
