import SalemCore
import SalemLibrary
import SalemPlayback
import SwiftUI

/// A tab of the library, with its own screens: Library on the iPhone (playlists played, albums and folders, and search
/// over all of it), or a shelf or a custom playlist in the sidebar (plan D30). Every playlist screen is reached by its
/// `PlaylistSource`, an artist's by its `Artist`.
struct LibraryView<Root: View>: View {
    let tab: AppTab
    @ViewBuilder let root: Root
    @Environment(Navigation.self) private var navigation

    var body: some View {
        NavigationStack(path: navigation.path(of: tab)) {
            root
                .navigationDestination(for: PlaylistSource.self) { PlaylistScreen(source: $0) }
                .navigationDestination(for: Artist.self) { ArtistView(artist: $0).backButtonHiddenOnMac() }
        }
    }
}

/// A playlist's screen, opened in a library tab or as a sidebar's tab.
struct PlaylistScreen: View {
    let source: PlaylistSource

    // The Mac's Back hidden on each screen, not around the switch: on a `Group` around it, the Mac stopped opening
    // them at all.
    var body: some View {
        switch source {
        case .folder(let sourceID, let path):
            FolderView(folder: Folder(sourceID: sourceID, path: path)).backButtonHiddenOnMac()
        case .album(let id): AlbumView(id: id).backButtonHiddenOnMac()
        case .custom: CustomPlaylistView(source: source).backButtonHiddenOnMac()
        case .mostPlayed: MostPlayedView().backButtonHiddenOnMac()
        }
    }
}

/// How a shelf shows its playlists, remembered per shelf (plan D15).
enum Layout: String {
    /// Rows, a small cover on the left.
    case list
    /// Large covers, two or more columns.
    case grid
}

/// List or grid, both in sight with the current one selected; on the Mac, the grid's zoom beside them.
struct LayoutPicker: View {
    @Binding var layout: Layout

    var body: some View {
        HStack(spacing: 12) {
            #if os(macOS)
                if layout == .grid { GridZoom.Buttons() }
            #endif
            Picker("Layout", selection: $layout.animation()) {
                Label("List", systemImage: "list.bullet").tag(Layout.list)
                Label("Grid", systemImage: "square.grid.2x2").tag(Layout.grid)
            }
            .pickerStyle(.segmented)
            .labelStyle(.iconOnly)
        }
        .controlSize(.small)
        .fixedSize()
    }
}

/// How large the grid's covers are, zoomed on the Mac with − and + or ⌘− and ⌘+ and remembered (D15); the iPhone and
/// the iPad keep the standard size.
enum GridZoom {
    static let standard = 150
    /// The covers' smallest width at each step.
    static let widths = [110, 130, 150, 180, 220, 270]

    /// The width `steps` away from `width`, within `widths`.
    static func zoom(_ width: Int, by steps: Int) -> Int {
        let current = widths.firstIndex { $0 >= width } ?? widths.count - 1
        return widths[min(max(current + steps, 0), widths.count - 1)]
    }

    static func canZoom(_ width: Int, by steps: Int) -> Bool { zoom(width, by: steps) != width }

    #if os(macOS)
        struct Buttons: View {
            @AppStorage(.gridCoverWidth) private var width = GridZoom.standard

            var body: some View {
                ControlGroup {
                    Button("Zoom Out", systemImage: "minus") { width = zoom(width, by: -1) }
                        .disabled(!canZoom(width, by: -1))
                    Button("Zoom In", systemImage: "plus") { width = zoom(width, by: 1) }
                        .disabled(!canZoom(width, by: 1))
                }
                .labelStyle(.iconOnly)
                .animation(.default, value: width)
            }
        }
    #endif
}

/// How the artists shelf is sorted.
enum ArtistOrder: String, CaseIterable, SortOrder {
    case name, nameDescending

    var label: String {
        switch self {
        case .name: String(localized: "Artist A–Z")
        case .nameDescending: String(localized: "Artist Z–A")
        }
    }
}

/// How the folders shelf is sorted.
enum FolderOrder: String, CaseIterable {
    case name, nameDescending
    /// The plays of the tracks under each, the most first; then by name.
    case plays
}

/// A sort order a menu can offer.
protocol SortOrder: Hashable, CaseIterable where AllCases: RandomAccessCollection {
    var label: String { get }
}

extension AlbumOrder: SortOrder {
    var label: String {
        switch self {
        case .artist: String(localized: "Artist A–Z")
        case .artistDescending: String(localized: "Artist Z–A")
        case .title: String(localized: "Album A–Z")
        case .titleDescending: String(localized: "Album Z–A")
        case .plays: String(localized: "Most Played")
        }
    }
}

extension AlbumOrder {
    var isDescending: Bool { self == .artistDescending || self == .titleDescending }

    /// Where the letter index jumps to in `albums`, sorted in this order; nil by plays or with few albums.
    func index(of albums: [Album]) -> [IndexSection: AlbumID]? {
        guard albums.count >= LetterIndex.minimumItems else { return nil }
        return switch self {
        case .artist, .artistDescending: IndexSection.firsts(of: albums) { $0.artist ?? "" }
        case .title, .titleDescending: IndexSection.firsts(of: albums, name: \.title)
        case .plays: nil
        }
    }
}

extension FolderOrder: SortOrder {
    var label: String {
        switch self {
        case .name: String(localized: "Name A–Z")
        case .nameDescending: String(localized: "Name Z–A")
        case .plays: String(localized: "Most Played")
        }
    }
}

/// The orders a shelf offers, the current one checked.
struct SortMenu<Order: SortOrder>: View {
    @Binding var order: Order

    var body: some View {
        Menu {
            // Inline: in a menu, a picker is otherwise a submenu on the Mac.
            Picker("Sort By", selection: $order.animation()) {
                ForEach(Order.allCases, id: \.self) { Text($0.label) }
            }
            .pickerStyle(.inline)
        } label: {
            Label(order.label, systemImage: "arrow.up.arrow.down").font(.footnote.weight(.medium))
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .accessibilityLabel("Sort")
        .accessibilityValue(order.label)
    }
}

/// "Add to Playlist": New Playlist… (named in `RootView`), then the custom playlists, the latest played first.
struct AddToPlaylistMenu: View {
    let addition: Addition
    /// Not offered: the playlist the tracks are in.
    var excluding: PlaylistSource?
    private var app: AppDelegate { .shared }
    @Environment(Navigation.self) private var navigation

    var body: some View {
        Menu("Add to Playlist", systemImage: "text.badge.plus") {
            Button("New Playlist…", systemImage: "plus") { navigation.addingToNewPlaylist = addition }
            Divider()
            ForEach(app.customPlaylists.filter { $0.source != excluding }) { playlist in
                Button(playlist.title) { Task { await app.add(addition, to: playlist.source) } }
            }
        }
    }
}

/// "Play Next" for a track of the playing playlist (plan D21): it moves to right after the current one. Nothing for
/// other playlists' tracks, or the current one.
struct PlayNextButton: View {
    let source: PlaylistSource
    let track: TrackID
    private var app: AppDelegate { .shared }

    var body: some View {
        if let player = app.player, player.playlist?.source == source, player.queue?.current != track {
            Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") { player.playNext(track) }
        }
    }
}

/// A song's Go to Album and Go to Artist, as in Now Playing; not to the album it's listed in.
struct GoToButtons: View {
    let track: TrackID
    /// The playlist it's listed in, if any.
    var source: PlaylistSource?
    private var app: AppDelegate { .shared }
    @Environment(Navigation.self) private var navigation

    var body: some View {
        // ponytail: shown for any song with an album, found on a click; one whose album or artist is gone (hidden
        // from Albums, plan D19) opens nothing. Finding them as the menu opens would hide those.
        if let album = app.track(track)?.albumKey {
            if source != .album(id: album) {
                Button("Go to Album", systemImage: "square.stack") {
                    go { try await $0.album(album).map { PlaylistSource.album(id: $0.id) } }
                }
            }
            Button("Go to Artist", systemImage: "music.microphone") { go { try await $0.artist(of: album) } }
        }
    }

    private func go<Destination: Hashable & Sendable>(
        to find: @escaping @Sendable (LibraryDatabase) async throws -> Destination?
    ) {
        guard let database = app.scanner?.database else { return }
        Task { if let destination = try? await find(database) { navigation.show(destination) } }
    }
}

/// Creates a custom playlist, asking its name.
struct NewPlaylistButton: View {
    private var app: AppDelegate { .shared }
    @State private var naming = false

    var body: some View {
        Button("New Playlist", systemImage: "plus") { naming = true }
            .font(.footnote.weight(.medium))
            .buttonStyle(.bordered)
            .controlSize(.small)
            .nameAlert("New Playlist", button: "Create", isPresented: $naming) { name in
                Task { await app.createPlaylist(named: name) }
            }
    }
}

extension View {
    /// An alert asking for a playlist's name, starting from `name`; `button` waits until there's one.
    func nameAlert(
        _ title: LocalizedStringKey, button: LocalizedStringKey, isPresented: Binding<Bool>, name: String = "",
        done: @escaping (String) -> Void
    ) -> some View {
        modifier(NameAlert(title: title, button: button, isPresented: isPresented, initial: name, done: done))
    }
}

private struct NameAlert: ViewModifier {
    let title: LocalizedStringKey
    let button: LocalizedStringKey
    @Binding var isPresented: Bool
    let initial: String
    let done: (String) -> Void
    @State private var name = ""

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    func body(content: Content) -> some View {
        content
            .alert(title, isPresented: $isPresented) {
                TextField("Name", text: $name)
                Button("Cancel", role: .cancel) {}
                // Read when tapped: an alert keeps the actions it was shown with, so a name worked out in `body`
                // would be whatever was typed when the button last changed (its first letter).
                Button(button) { done(trimmed) }.disabled(trimmed.isEmpty)
            }
            .onChange(of: isPresented) { _, shown in
                if shown { name = initial }
            }
    }
}

/// The library's three shelves.
enum Shelf: String, CaseIterable {
    case playlists = "Playlists"
    case artists = "Artists"
    case albums = "Albums"
    case folders = "Folders"

    var title: LocalizedStringResource {
        switch self {
        case .playlists: "Playlists"
        case .artists: "Artists"
        case .albums: "Albums"
        case .folders: "Folders"
        }
    }

    /// Its symbol in the sidebar.
    var systemImage: String {
        switch self {
        case .playlists: "music.note.list"
        case .artists: "music.microphone"
        case .albums: "square.stack"
        case .folders: "folder"
        }
    }
}

/// The library's top: one of three shelves, picked at the top and remembered, or the one picked in the sidebar
/// (`fixed`); search replaces it while typing.
struct LibraryHome: View {
    var fixed: Shelf?
    @AppStorage(.playlistsLayout) private var playlistsLayout = Layout.grid
    @AppStorage(.artistsLayout) private var artistsLayout = Layout.grid
    @AppStorage(.albumsLayout) private var albumsLayout = Layout.grid
    @AppStorage(.foldersLayout) private var foldersLayout = Layout.list
    @AppStorage(.albumOrder) private var albumOrder = AlbumOrder.artist
    @AppStorage(.artistOrder) private var artistOrder = ArtistOrder.name
    @AppStorage(.folderOrder) private var folderOrder = FolderOrder.name
    @Environment(Navigation.self) private var navigation
    @State private var query = ""
    @State private var searching = false
    private var app: AppDelegate { .shared }

    private var shelf: Shelf { fixed ?? navigation.shelf }

    var body: some View {
        Group {
            if !query.isEmpty {
                SearchResultsList(query: query, first: shelf)
            } else {
                // The picker is the shelf's pinned header, inside its scroll view: it follows a pull to refresh, and
                // stays at the top while scrolling. A bar outside the scroll view changed the safe area whenever the
                // large title collapsed, which moved the content, which expanded the title: on a slow pull it shook.
                switch shelf {
                case .playlists: PlaylistShelf(layout: playlistsLayout) { header(controls: $0) }
                case .artists: ArtistShelf(layout: artistsLayout, order: artistOrder) { header(controls: $0) }
                case .albums: AlbumShelf(layout: albumsLayout, order: albumOrder) { header(controls: $0) }
                case .folders: FolderShelf(layout: foldersLayout, order: folderOrder) { header(controls: $0) }
                }
            }
        }
        .navigationTitle(fixed.map { Text($0.title) } ?? Text("Library"))
        .searchable(
            text: $query, isPresented: $searching, placement: .libraryDrawer,
            prompt: "Titles, artists, albums"
        )
        .onChange(of: navigation.pendingSearch, initial: true) { _, pending in
            // Only the one asked: the other shelves' tabs stay alive behind it. Also as this one is first built.
            if pending == fixed.map(AppTab.shelf) ?? .library { (searching, navigation.pendingSearch) = (true, nil) }
        }
        #if os(iOS)  // the Mac has it in View
            .toolbar {
                Menu("More", systemImage: "ellipsis") {
                    Toggle("Downloaded Only", systemImage: "arrow.down.circle", isOn: Bindable(app).downloadedOnly)
                }
            }
        #endif
    }

    /// The shelf picker, and under it the shelf's sort order (Playlists have one: latest played first) and layout,
    /// unless the shelf is empty: nothing to sort or lay out.
    private func header(controls: Bool) -> some View {
        VStack(spacing: 10) {
            if fixed == nil {
                Picker("Show", selection: Bindable(navigation).shelf) {
                    ForEach(Shelf.allCases, id: \.self) { Text($0.title) }
                }
                .pickerStyle(.segmented)
            }
            // Playlists can be created from here even when there are none yet.
            if controls || shelf == .playlists {
                HStack {
                    switch shelf {
                    case .playlists: NewPlaylistButton()
                    case .artists: SortMenu(order: $artistOrder)
                    case .albums: SortMenu(order: $albumOrder)
                    case .folders: SortMenu(order: $folderOrder)
                    }
                    Spacer()
                    if controls { LayoutPicker(layout: layout) }
                }
            }
        }
    }

    /// The layout of the shelf showing.
    private var layout: Binding<Layout> {
        switch shelf {
        case .playlists: $playlistsLayout
        case .artists: $artistsLayout
        case .albums: $albumsLayout
        case .folders: $foldersLayout
        }
    }
}
