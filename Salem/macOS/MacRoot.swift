import SalemCore
import SalemLibrary
import SwiftUI

/// The Mac's window (plan D30): a sidebar of the shelves, Sources and the playlists, beside one navigation stack, with
/// the player in the toolbar and Now Playing in the inspector. Not the iPad's sidebar `TabView`: on the Mac, its tabs
/// share one stack, which keeps the path of the first tab it showed for all of them.
struct MacRoot: View {
    /// The Playlists shelf, in the order dragged here.
    let playlists: [PlaylistSummary]
    @Binding var namingPlaylist: Bool
    private var app: AppDelegate { .shared }
    @Environment(Navigation.self) private var navigation
    @Environment(\.openWindow) private var openWindow
    /// Now Playing in the inspector: this window's, open unless closed.
    @SceneStorage("showsInspector") private var showsInspector = true
    @AppStorage(RootView.playlistOrderKey) private var playlistOrder = Data()

    var body: some View {
        NavigationSplitView {
            List(selection: selection) {
                ForEach(Shelf.allCases, id: \.self) { shelf in
                    Label(shelf.title, systemImage: shelf.systemImage).tag(AppTab.shelf(shelf))
                }
                Label("Downloads", systemImage: "arrow.down.circle")
                    .badge(app.sync?.pendingDownloads ?? 0)
                    .tag(AppTab.downloads)  // last: after it, the badge hid the tag from the selection
                Label("Sources", systemImage: "externaldrive").tag(AppTab.sources)
                Section {
                    // Always listed, unlike on the shelf, where it waits for a first play (plan D23).
                    HStack {
                        Label("Most Played", systemImage: "chart.bar")
                        PlayingMark { if case .mostPlayed = $0 { true } else { false } }  // of any period
                    }
                    .tag(AppTab.mostPlayed)
                    ForEach(playlists) { SidebarPlaylist(playlist: $0).tag(AppTab.playlist($0.source)) }
                        .onMove { from, to in
                            var order = playlists.map(\.source)
                            order.move(fromOffsets: from, toOffset: to)
                            playlistOrder = (try? JSONEncoder().encode(order)) ?? Data()
                        }
                } header: {
                    HStack {
                        Text("Playlists")
                        Spacer()
                        Button("New Playlist", systemImage: "plus") { namingPlaylist = true }
                            .labelStyle(.iconOnly)
                            .buttonStyle(.borderless)
                    }
                }
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200, max: 300)
        } detail: {
            // A stack of its own for each tab, so it reads that tab's path, kept in `Navigation` for coming back.
            LibraryView(tab: navigation.tab) { root }
                .id(navigation.tab)
        }
        // Around the split view, not on the detail: there, a screen's own toolbar replaced them as it opened.
        .toolbar {
            // Back first, on its own: the system's would follow the player (`backButtonHiddenOnMac`).
            ToolbarItem(placement: .navigation) {
                Button("Back", systemImage: "chevron.backward") { navigation.back() }
                    .disabled(!navigation.canGoBack)
            }
            .sharedBackgroundVisibility(.hidden)
            if let player = app.player { PlayerToolbar(player: player) }
        }
        .inspector(isPresented: $showsInspector) {
            NowPlayingInspector()
                .inspectorColumnWidth(min: 260, ideal: 320, max: 480)
                // In the inspector's part of the toolbar, where it stays, beside Search, while closed.
                .toolbar {
                    Button(
                        showsInspector ? "Hide Now Playing" : "Show Now Playing",
                        systemImage: "sidebar.trailing"
                    ) {
                        withAnimation { showsInspector.toggle() }
                    }
                }
        }
        .toolbar(removing: .title)  // the sidebar says where you are; the toolbar holds the player
        .frame(minWidth: 960, minHeight: 600)  // the toolbar's player and the inspector beside the content
        .modifier(ImportsMusic())  // music dropped anywhere in the window, or File › Import Music…
        .onAppear { app.openWindow = openWindow }  // for the menu bar icon's menu
    }

    /// The sidebar's row: never none, so a click on a section's header keeps what shows.
    private var selection: Binding<AppTab?> {
        Binding {
            navigation.tab
        } set: {
            if let tab = $0 { navigation.tab = tab }
        }
    }

    /// What the tab shows at its top.
    @ViewBuilder private var root: some View {
        switch navigation.tab {
        case .shelf(let shelf): LibraryHome(fixed: shelf)
        case .mostPlayed: MostPlayedView()
        case .playlist(let source): PlaylistScreen(source: source)
        case .downloads: DownloadsView()
        case .sources: SourcesView()
        // Not in the Mac's sidebar: `Navigation.adapt` turns the Library into its shelf; Settings is a window.
        case .library, .settings: LibraryHome()
        }
    }
}

/// A playlist in the sidebar, with the shelf's actions in its context menu: Play and Shuffle, then taking a folder off
/// the shelf, or renaming or deleting a custom playlist.
private struct SidebarPlaylist: View {
    let playlist: PlaylistSummary
    private var app: AppDelegate { .shared }
    @State private var renaming = false
    @State private var deleting = false

    var body: some View {
        HStack {
            Label(playlist.title, systemImage: playlist.source.sidebarSymbol)
            KeptMark(source: playlist.source)
            PlayingMark { $0 == playlist.source }
        }
        .contextMenu {
            Button("Play", systemImage: "play.fill") { Task { await app.play(playlist.source) } }
            Button("Shuffle", systemImage: "shuffle") { Task { await app.shuffle(playlist.source) } }
            KeepDownloadedToggle(source: playlist.source)
            Divider()
            if case .custom = playlist.source {
                Button("Rename…", systemImage: "pencil") { renaming = true }
                Button("Delete Playlist…", systemImage: "trash", role: .destructive) { deleting = true }
            } else {
                Button("Remove From Playlists", systemImage: "minus.circle") {
                    Task { await app.setListed(playlist.source, false) }
                }
            }
        }
        .customPlaylistActions(playlist.source, name: playlist.title, renaming: $renaming, deleting: $deleting)
    }
}

/// The bars that follow the music at the end of the playlist's row, while it plays.
private struct PlayingMark: View {
    /// Whether the playlist playing is this row's.
    let isRow: (PlaylistSource) -> Bool
    private var app: AppDelegate { .shared }

    var body: some View {
        if let player = app.player, let source = player.playlist?.source, isRow(source),
            player.isPlaying || player.fetching != nil
        {
            Spacer()
            PlayingIndicator()
        }
    }
}
