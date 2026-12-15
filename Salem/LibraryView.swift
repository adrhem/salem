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
    static let key = "grid.coverWidth"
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
            @AppStorage(GridZoom.key) private var width = GridZoom.standard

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

    /// The shelf picked in Library, remembered (plan D15).
    static let key = "librarySection"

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
    @AppStorage("layout.playlists") private var playlistsLayout = Layout.grid
    @AppStorage("layout.artists") private var artistsLayout = Layout.grid
    @AppStorage("layout.albums") private var albumsLayout = Layout.grid
    @AppStorage("layout.folders") private var foldersLayout = Layout.list
    @AppStorage("order.albums") private var albumOrder = AlbumOrder.artist
    @AppStorage("order.artists") private var artistOrder = ArtistOrder.name
    @AppStorage("order.folders") private var folderOrder = FolderOrder.name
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

/// Playlists as a list or a grid of covers, under a header pinned to the top while scrolling. Both are lazy: a row
/// or cell is built when it scrolls near the screen, and its cover is decoded then, off the main thread, and dropped
/// when it leaves (`Cover`), so scrolling costs the same with 20 albums or 2,000 (plan D16).
struct CoverCollection<Data: RandomAccessCollection, Tile: View, Header: View, Footer: View>: View
where Data.Element: Identifiable, Data.Element.ID: Sendable {
    let layout: Layout
    let data: Data
    /// The first item of each A–Z section, for a `LetterIndex` on the right; nil for none (sorted by plays, or few).
    var index: [IndexSection: Data.Element.ID]?
    /// Whether `data` runs Z to A, and so the index.
    var descending = false
    @ViewBuilder let tile: (Data.Element) -> Tile
    @ViewBuilder var header: () -> Header
    /// Below the playlists: loose tracks, or what to show when there's nothing.
    @ViewBuilder var footer: () -> Footer

    @AppStorage(GridZoom.key) private var coverWidth = GridZoom.standard
    @State private var position = ScrollPosition()
    /// The pinned header's height: a jump lands this far down, below it.
    @State private var headerHeight: CGFloat = 0
    /// Set by a jump to an item, until the scroll that follows moves it out from under the header.
    @State private var clearsHeader = false

    var body: some View {
        scrollView
            .scrollPosition($position)
            // A jump puts the item at the top, under the pinned header: once there, scroll back by the header's height.
            // `scrollTo(y:)` counts from the content's top; `contentOffset` from above the bars over it.
            .onScrollGeometryChange(for: CGFloat.self, of: { $0.contentOffset.y + $0.contentInsets.top }) {
                _, offset in
                guard clearsHeader else { return }
                clearsHeader = false
                position.scrollTo(y: offset - headerHeight)
            }
            // A jump that didn't scroll (its item was already as far as the list goes) leaves no change to wait for:
            // the user's next drag must not be the one moved.
            .onScrollPhaseChange { _, phase in
                if phase == .interacting { clearsHeader = false }
            }
            .overlay(alignment: .trailing) {
                if let index, LetterIndex.isAvailable {
                    GeometryReader { geometry in
                        LetterIndex(
                            sections: descending ? IndexSection.all.reversed() : IndexSection.all,
                            present: Set(index.keys), height: geometry.size.height
                        ) { section in
                            guard let id = index[section] else { return }
                            clearsHeader = true
                            position.scrollTo(id: id, anchor: .top)
                        }
                        .padding(.trailing, 2)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                    }
                    .padding(.top, headerHeight)  // below the pinned header, clear of its controls
                }
            }
    }

    private var scrollView: some View {
        ScrollView {
            LazyVStack(spacing: 16, pinnedViews: [.sectionHeaders]) {
                Section {
                    switch layout {
                    case .grid:
                        LazyVGrid(
                            columns: [
                                GridItem(.adaptive(minimum: CGFloat(coverWidth)), spacing: 16, alignment: .top)
                            ], spacing: 20
                        ) {
                            ForEach(data, content: tile)
                        }
                        .padding(.horizontal)
                        .padding(.trailing, index == nil ? 0 : 10)  // clear of the index
                    case .list:
                        if !data.isEmpty {
                            LazyVStack(spacing: 0) {
                                ForEach(data) { item in
                                    tile(item).padding(.horizontal).padding(.vertical, 8)
                                    if item.id != data.last?.id { Divider().padding(.leading, 76) }
                                }
                            }
                            .card()
                            .padding(.trailing, index == nil ? 0 : 10)
                        }
                    }
                    footer()
                } header: {
                    header()
                        .padding(.horizontal)
                        .padding(.vertical, 8)
                        .background(Color.groupedBackground)
                        .onGeometryChange(for: CGFloat.self, of: \.size.height) { headerHeight = $0 }
                }
            }
            .padding(.bottom)
        }
        .background(Color.groupedBackground)
    }
}

extension View {
    /// Rows grouped on a rounded card, as an inset grouped list draws them.
    func card() -> some View {
        background(Color.secondaryGroupedBackground, in: .rect(cornerRadius: 24))
            .padding(.horizontal)
    }
}

/// A playlist as a row or as a cell, opening its screen. The one playing has its name in the accent color.
struct PlaylistTile: View {
    let summary: PlaylistSummary
    let layout: Layout
    /// The cover's stand-in while there's none.
    var placeholder = "music.note"
    /// In a `List`, which draws the row's chevron and highlight itself; on a shelf's card, the tile draws them.
    var inList = false
    /// Where folders and custom playlists mix (the Playlists shelf, search): each one's kind under its title.
    var showsKind = false
    private var app: AppDelegate { .shared }
    @State private var renaming = false
    @State private var deleting = false

    var body: some View {
        let link = NavigationLink(value: summary.source) {
            switch layout {
            case .list: row
            case .grid: cell
            }
        }
        Group { if inList { link } else { link.buttonStyle(.plain).hoverHighlight() } }
            .contextMenu {
                Button("Play", systemImage: "play.fill") { Task { await app.play(summary.source) } }
                Button("Shuffle", systemImage: "shuffle") { Task { await app.shuffle(summary.source) } }
                AddToPlaylistMenu(addition: .playlist(summary.source), excluding: summary.source)
                KeepDownloadedToggle(source: summary.source)
                if case .custom = summary.source {
                    Divider()
                    Button("Rename…", systemImage: "pencil") { renaming = true }
                    Button("Delete Playlist…", systemImage: "trash", role: .destructive) { deleting = true }
                }
                if case .folder(let sourceID, let path) = summary.source {
                    let folder = Folder(sourceID: sourceID, path: path)
                    let hidden = app.isHiddenFromAlbums(folder)
                    Divider()
                    if app.listed.contains(summary.source) {
                        Button("Remove From Playlists", systemImage: "minus.circle") {
                            Task { await app.setListed(summary.source, false) }
                        }
                    } else {
                        Button("Add to Playlists", systemImage: "plus.circle") {
                            Task { await app.setListed(summary.source, true) }
                        }
                    }
                    Toggle(
                        "Hide From Albums", systemImage: "square.stack",
                        isOn: Binding {
                            hidden
                        } set: { on in
                            Task { await app.setHiddenFromAlbums(folder, on) }
                        }
                    )
                    // Hidden with the folder it's in: shown again from there.
                    .disabled(hidden && !app.hiddenFromAlbums.contains(folder))
                }
            }
            .customPlaylistActions(summary.source, name: summary.name, renaming: $renaming, deleting: $deleting)
            // VoiceOver focuses the link, not the play button inside it.
            .accessibilityAction(named: "Play") { Task { await app.play(summary.source) } }
            .accessibilityAction(named: "Shuffle") { Task { await app.shuffle(summary.source) } }
    }

    private var isPlaying: Bool { app.player?.playlist?.source == summary.source }

    private var row: some View {
        HStack(spacing: 12) {
            PlaylistCover(
                source: summary.source, title: summary.name, artworkIDs: summary.artworkIDs, size: 48,
                placeholder: placeholder
            )
            .frame(width: 48, height: 48)
            .clipShape(.rect(cornerRadius: 6))
            VStack(alignment: .leading) {
                HStack(spacing: 4) {
                    Text(summary.name).foregroundStyle(isPlaying ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                    KeptMark(source: summary.source)
                }
                if showsKind || summary.detail != nil {
                    subtitle.font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            Spacer()
            PlayOrPlaying(isCurrent: isPlaying, title: summary.name) { await app.play(summary.source) }
            if !inList { Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(.tertiary) }
        }
        .contentShape(.rect)
    }

    private var cell: some View {
        VStack(alignment: .leading, spacing: 2) {
            PlaylistCover(
                source: summary.source, title: summary.name, artworkIDs: summary.artworkIDs, size: 200,
                placeholder: placeholder
            )
            .clipShape(.rect(cornerRadius: 10))
            .overlay(alignment: .bottomTrailing) {
                PlayOrPlaying(isCurrent: isPlaying, title: summary.name) { await app.play(summary.source) }
                    .background(.regularMaterial, in: .circle)
                    .padding(4)
            }
            .padding(.bottom, 6)
            HStack(spacing: 4) {
                Text(summary.name).font(.subheadline.weight(.semibold))
                    .foregroundStyle(isPlaying ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                KeptMark(source: summary.source).font(.subheadline)
            }
            subtitle.font(.footnote).foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .contentShape(.rect)
    }

    /// The line under the title; with `showsKind`, "Playlist" or a folder's symbol and the folder it's in.
    @ViewBuilder private var subtitle: some View {
        switch (showsKind, summary.source) {
        case (true, .custom): Label("Playlist", systemImage: "music.note.list")
        case (true, .folder): Label(summary.detail ?? String(localized: "Folder"), systemImage: "folder")
        case (true, .mostPlayed): Label(summary.detail ?? "", systemImage: "chart.bar")
        default: Text(summary.detail ?? " ")
        }
    }
}

/// A playlist's cover (plan D16, Phase 5): four different album covers in a 2×2 grid when it has them, else its first
/// one. A custom playlist with none shows its name on the accent color. Built from the thumbnails when shown, so
/// nothing is stored.
struct PlaylistCover: View {
    let source: PlaylistSource
    let title: String
    let artworkIDs: [String]
    /// The side it's shown at, in points, for a thumbnail decoded at that size; nil for the full-size cover (a
    /// playlist's screen).
    let size: CGFloat?
    var placeholder = "music.note"
    private var app: AppDelegate { .shared }
    @AppStorage(Accent.key) private var accent = Accent.red

    var body: some View {
        if artworkIDs.count >= 4 {
            Grid(horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    quarter(0)
                    quarter(1)
                }
                GridRow {
                    quarter(2)
                    quarter(3)
                }
            }
            .accessibilityHidden(true)
        } else if artworkIDs.isEmpty, source.asFolder == nil, !source.isAlbum {
            LinearGradient(
                colors: [accent.color, accent.color.opacity(0.6)], startPoint: .topLeading, endPoint: .bottomTrailing
            )
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                Text(title)
                    .font(.system(size: (size ?? 240) / 6, weight: .bold))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .minimumScaleFactor(0.5)
                    .padding((size ?? 240) / 12)
            }
            .accessibilityHidden(true)  // the name is next to it
        } else {
            Cover(
                url: app.coverURL(artworkIDs.first, thumbnail: size != nil), thumbnail: size, placeholder: placeholder)
        }
    }

    /// A quarter of the grid: a thumbnail is enough even on a playlist's screen (600 px for ~120 pt).
    private func quarter(_ index: Int) -> some View {
        Cover(url: app.coverURL(artworkIDs[index], thumbnail: true), thumbnail: (size ?? 240) / 2)
    }
}

/// On a tile: the playing mark while it plays, which pauses it; a play button otherwise, so a playlist starts (or
/// resumes, per its rules, or after a pause) without opening it. A button inside the tile's link: the innermost
/// control takes the tap.
struct PlayOrPlaying: View {
    /// The playlist loaded in the player, playing or paused.
    let isCurrent: Bool
    let title: String
    let play: () async -> Void
    private var app: AppDelegate { .shared }

    var body: some View {
        Group {
            if isCurrent, app.player?.isPlaying == true || app.player?.fetching != nil {
                Button {
                    app.player?.pause()
                } label: {
                    PlayingIndicator()
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Pause \(title)")
            } else {
                Button("Play \(title)", systemImage: "play.fill") { Task { await play() } }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
            }
        }
        .frame(width: 36, height: 36)
        .contentShape(.circle)
    }
}

/// Marks what's playing: four bars that follow the music, from the bass to the treble (the visualizer's spectrum, plan
/// D24, 20 times a second: a small mark needs no more). Still while paused. With Reduce Motion, or over AirPlay with no
/// samples, an animated symbol instead, as the visualizer gives way to the cover there.
/// The accent is read directly, not from `.tint`: track rows are buttons tinted `.primary` so their text isn't all in
/// the accent.
struct PlayingIndicator: View {
    private var app: AppDelegate { .shared }
    @AppStorage(Accent.key) private var accent = Accent.red
    @ScaledMetric private var side: CGFloat = 17
    @State private var spectrum = Spectrum(bands: 4)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if app.player?.fetching != nil {
            // Downloading to play (plan D25).
            ProgressView().controlSize(.small).frame(width: side, height: side).accessibilityLabel("Loading")
        } else if reduceMotion || app.engine?.isOnAirPlay == true {
            Image(systemName: "waveform")
                .foregroundStyle(accent.color)
                .symbolEffect(.variableColor.iterative, isActive: app.player?.isPlaying ?? false)
                .accessibilityLabel("Now playing")
        } else {
            bars
        }
    }

    private var bars: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 20, paused: !(app.player?.isPlaying ?? false))) { timeline in
            let levels = spectrum.levels(
                from: app.engine?.tap, at: app.engine?.elapsed ?? 0, now: timeline.date.timeIntervalSinceReferenceDate)
            Canvas { context, size in
                let unit = size.width / CGFloat(levels.count * 3 - 1)  // bars two units wide, one apart
                for (index, level) in levels.enumerated() {
                    // A stub at −60 dB or below, the full height at −10 dB.
                    let height = size.height * CGFloat(min(max((level + 60) / 50, 0.15), 1))
                    let bar = CGRect(
                        x: CGFloat(index * 3) * unit, y: size.height - height, width: 2 * unit, height: height)
                    context.fill(Path(roundedRect: bar, cornerRadius: unit), with: .color(accent.color))
                }
            }
        }
        .frame(width: side, height: side)
        .onAppear { AudioTap.reading(true) }
        .onDisappear { AudioTap.reading(false) }
        .accessibilityElement()
        .accessibilityLabel("Now playing")
    }
}

/// Most Played first, once anything was played (plan D23), then the playlists added to the shelf (plan D20), the
/// latest played first.
struct PlaylistShelf<Header: View>: View {
    let layout: Layout
    /// Given whether there's anything to show (true until loaded).
    @ViewBuilder let header: (Bool) -> Header
    private var app: AppDelegate { .shared }
    @AppStorage(AppDelegate.mostPlayedPeriodKey) private var period = PlayPeriod.month
    @State private var playlists: [PlaylistSummary]?

    var body: some View {
        CoverCollection(layout: layout, data: playlists ?? []) {
            PlaylistTile(summary: $0, layout: layout, showsKind: true)
        } header: {
            header(playlists?.isEmpty != true)
        } footer: {
            if playlists?.isEmpty == true {
                ContentUnavailableView(
                    "No playlists yet", systemImage: "music.note.list",
                    description: Text("Create one, or add folders from Folders.")
                )
                .padding(.top, 60)
            }
        }
        .refreshable { await app.refresh() }
        // Again when a scan changed the library or the shelf changed. Not as another playlist starts playing: its new
        // place shows when the shelf does again, instead of under the pointer that played it.
        .task(id: [AnyHashable(app.libraryRevision), app.listed, period]) {
            let mostPlayed = try? await app.scanner?.database.summary(
                of: .mostPlayed(period: app.shelfPeriod(picked: period)))
            let loaded = (try? await app.scanner?.database.listedPlaylists(downloadedOnly: app.downloadedOnly)) ?? []
            guard !Task.isCancelled else { return }  // a newer load replaces this one: keep what's shown
            playlists = (mostPlayed.map { [$0] } ?? []) + loaded
        }
    }
}

/// Every album, or an artist's.
struct AlbumShelf<Header: View>: View {
    let layout: Layout
    var order = AlbumOrder.artist
    /// Only this artist's albums, by title (`order` doesn't apply).
    var artist: Artist?
    /// Given whether there's anything to show (true until loaded).
    @ViewBuilder let header: (Bool) -> Header
    private var app: AppDelegate { .shared }
    /// Nil until loaded.
    @State private var albums: [Album]?
    @State private var index: [IndexSection: AlbumID]?

    var body: some View {
        CoverCollection(layout: layout, data: albums ?? [], index: index, descending: order.isDescending) {
            PlaylistTile(summary: PlaylistSummary($0), layout: layout)
        } header: {
            header(albums?.isEmpty != true)
        } footer: {
            if albums?.isEmpty == true {
                ContentUnavailableView(
                    "No albums yet", systemImage: "square.stack",
                    description: Text("Add a server or copy album folders into Salem (see Sources).")
                )
                .padding(.top, 60)
            }
        }
        .refreshable { await app.refresh() }
        // By plays, again at each track change: a play is counted by then.
        .task(id: "\(app.libraryRevision) \(order) \(order == .plays ? app.player?.queue?.current ?? "" : "")") {
            guard let database = app.scanner?.database else { return }
            let loaded =
                if let artist {
                    (try? await database.albums(by: artist, downloadedOnly: app.downloadedOnly)) ?? []
                } else {
                    (try? await database.albums(order, downloadedOnly: app.downloadedOnly)) ?? []
                }
            guard !Task.isCancelled else { return }
            albums = loaded
            index = artist == nil ? order.index(of: loaded) : nil
        }
    }
}

/// Every artist with an album (plan D14), opening its albums.
struct ArtistShelf<Header: View>: View {
    let layout: Layout
    let order: ArtistOrder
    /// Given whether there's anything to show (true until loaded).
    @ViewBuilder let header: (Bool) -> Header
    private var app: AppDelegate { .shared }
    /// By name; nil until loaded.
    @State private var artists: [Artist]?

    var body: some View {
        let sorted = order == .name ? artists ?? [] : (artists ?? []).reversed()
        CoverCollection(
            layout: layout, data: sorted,
            index: sorted.count < LetterIndex.minimumItems ? nil : IndexSection.firsts(of: sorted, name: \.name),
            descending: order == .nameDescending
        ) {
            ArtistTile(artist: $0, layout: layout)
        } header: {
            header(artists?.isEmpty != true)
        } footer: {
            if artists?.isEmpty == true {
                ContentUnavailableView(
                    "No artists yet", systemImage: "music.microphone",
                    description: Text("Add a server or copy album folders into Salem (see Sources).")
                )
                .padding(.top, 60)
            }
        }
        .refreshable { await app.refresh() }
        .task(id: app.libraryRevision) {
            guard let loaded = try? await app.scanner?.database.artists(downloadedOnly: app.downloadedOnly),
                !Task.isCancelled
            else { return }
            artists = loaded
        }
    }
}

/// An artist on its shelf: a round cover over its name in the grid, a row in the list.
struct ArtistTile: View {
    let artist: Artist
    let layout: Layout
    private var app: AppDelegate { .shared }

    var body: some View {
        NavigationLink(value: artist) {
            switch layout {
            case .list:
                HStack {
                    ArtistRow.label(artist)
                    Spacer()
                    Image(systemName: "chevron.right").font(.footnote.bold()).foregroundStyle(.tertiary)
                }
                .contentShape(.rect)
            case .grid:
                VStack(spacing: 2) {
                    Cover(url: app.coverURL(artist.artworkID, thumbnail: true), thumbnail: 200, placeholder: "person")
                        .clipShape(.circle)
                        .padding(.bottom, 6)
                    Text(artist.name).font(.subheadline.weight(.semibold))
                    Text("\(artist.albumCount) albums").font(.footnote).foregroundStyle(.secondary)
                }
                .lineLimit(1)
                .contentShape(.rect)
            }
        }
        .buttonStyle(.plain)
        .hoverHighlight()
    }
}

/// An artist's albums, shown as the Albums shelf is (list or grid).
struct ArtistView: View {
    let artist: Artist
    @AppStorage("layout.albums") private var layout = Layout.grid

    var body: some View {
        AlbumShelf(layout: layout, artist: artist) { _ in
            HStack {
                Spacer()
                LayoutPicker(layout: $layout)
            }
        }
        .navigationTitle(artist.name)
    }
}

/// The folders at the top of the one source with music, then the files loose there; with several sources, one folder
/// per source, named after it.
struct FolderShelf<Header: View>: View {
    let layout: Layout
    let order: FolderOrder
    /// Given whether there's anything to show (true until loaded).
    @ViewBuilder let header: (Bool) -> Header
    private var app: AppDelegate { .shared }
    /// The folders shown, sorted by name; nil until loaded.
    @State private var folders: [NamedFolder]?
    /// The one source's top, whose loose files show below its folders; nil with several sources.
    @State private var top: Folder?
    @State private var looseTracks: [FolderContents.Entry] = []
    /// Plays by folder name, loaded only for `.plays`.
    @State private var plays: [String: Int] = [:]
    @State private var index: [IndexSection: Folder]?

    var body: some View {
        CoverCollection(layout: layout, data: sorted, index: index, descending: order == .nameDescending) { folder in
            FolderTile(folder: folder.id, layout: layout)
        } header: {
            header(folders?.isEmpty != true || !looseTracks.isEmpty)
        } footer: {
            if let top, !looseTracks.isEmpty {
                LazyVStack(alignment: .leading, spacing: 14) { TrackList(folder: top, entries: looseTracks) }
                    .padding()
                    .card()
            } else if folders?.isEmpty == true {
                ContentUnavailableView(
                    "No music yet", systemImage: "music.note",
                    description: Text("Add a server or copy album folders into Salem (see Sources).")
                )
                .padding(.top, 60)
            }
        }
        .refreshable { await app.refresh() }
        // By plays, again at each track change: a play is counted by then.
        .task(id: "\(app.libraryRevision) \(order) \(order == .plays ? app.player?.queue?.current ?? "" : "")") {
            guard let database = app.scanner?.database else { return }
            let sources = (try? await database.sourcesWithFiles(downloadedOnly: app.downloadedOnly)) ?? []
            var (top, loose, named, counted): (Folder?, [FolderContents.Entry], [NamedFolder], [String: Int])
            if sources.count == 1, let id = sources[0].id {
                let folder = Folder(sourceID: id, path: "")
                let contents =
                    (try? await database.contents(of: folder, downloadedOnly: app.downloadedOnly)) ?? FolderContents()
                top = folder
                loose = contents.tracks
                named = contents.folders.map { NamedFolder(id: folder.appending($0), name: $0) }
                counted = order == .plays ? (try? await database.plays(byFolderIn: folder)) ?? [:] : [:]
            } else {
                // ponytail: several sources sort by name even for Most Played; inside each one, plays count.
                (top, loose, counted) = (nil, [], [:])
                named = sources.compactMap { source in
                    source.id.map { NamedFolder(id: Folder(sourceID: $0, path: ""), name: source.name) }
                }
            }
            guard !Task.isCancelled else { return }
            (self.top, looseTracks, folders, plays) = (top, loose, named, counted)
            index =
                order == .plays || named.count < LetterIndex.minimumItems
                ? nil : IndexSection.firsts(of: sorted, name: \.name)
        }
    }

    /// The folders in `order`. They come sorted by name.
    private var sorted: [NamedFolder] {
        let folders = folders ?? []
        switch order {
        case .name: return folders
        case .nameDescending: return folders.reversed()
        case .plays: return folders.sorted(byPlays: plays, name: \.name)
        }
    }

    struct NamedFolder: Identifiable {
        let id: Folder
        let name: String
    }
}

/// A folder's tile, its cover looked up only once it's near the screen.
struct FolderTile: View {
    let folder: Folder
    let layout: Layout
    var inList = false
    private var app: AppDelegate { .shared }
    @State private var summary: PlaylistSummary?

    var body: some View {
        PlaylistTile(
            summary: summary
                ?? PlaylistSummary(source: .folder(folder), title: folder.name),
            layout: layout, placeholder: "folder", inList: inList
        )
        .task(id: app.libraryRevision) {
            let found = try? await app.scanner?.database.summary(of: .folder(folder))
            guard !Task.isCancelled else { return }
            summary = found
        }
    }
}

/// Tracks loose in a folder: a tap plays the folder from that track.
struct TrackList: View {
    let folder: Folder
    let entries: [FolderContents.Entry]
    /// When shuffled: the cycle to list `entries` by, those played dimmed (`AppDelegate.shownQueue`).
    var queue: QueueState?
    private var app: AppDelegate { .shared }

    var body: some View {
        let shown = queue.map { $0.inPlayOrder(entries) { app.playerID($0.track.blobID) } } ?? entries
        let played = Set(queue?.played ?? [])
        Section {
            ForEach(shown) { entry in
                Button {
                    Task { await app.play(.folder(folder), startingAt: entry.track.blobID) }
                } label: {
                    TrackRow(
                        title: entry.title, artist: subtitle(entry), duration: entry.track.duration,
                        isCurrent: app.isCurrent(entry.track.blobID),
                        played: played.contains(app.playerID(entry.track.blobID)),
                        available: app.canPlay(entry.track.blobID))
                }
                .tint(.primary)
                .contextMenu {
                    PlayNextButton(source: .folder(folder), track: entry.track.blobID)
                    AddToPlaylistMenu(addition: .tracks([entry.track.blobID]))
                    GoToButtons(track: entry.track.blobID)
                }
            }
        }
    }

    /// The artist, then the subfolder of a track that's in one (a shuffled or searched list mixes them): "Miles
    /// Davis · Kind of Blue".
    private func subtitle(_ entry: FolderContents.Entry) -> String? {
        [entry.track.artist, entry.subfolder(under: folder)].compactMap(\.self).filter { !$0.isEmpty }
            .joined(separator: " · ")
    }
}

extension FolderContents.Entry {
    /// The subfolder of `folder` it's in, as a relative path ("Kind of Blue"); nil when it's directly in `folder`.
    func subfolder(under folder: Folder) -> String? {
        let rest = path.dropFirst(folder.path.isEmpty ? 0 : folder.path.count + 1)
        return rest.lastIndex(of: "/").map { String(rest[..<$0]) }
    }
}

/// What a search finds as you type: artists, albums, playlists played, folders and songs, with the kind of the shelf
/// it was typed on first. A song plays in its album.
struct SearchResultsList: View {
    let query: String
    let first: Shelf
    private var app: AppDelegate { .shared }
    @State private var results: SearchResults?
    /// Loaded once per library change, then filtered per keystroke: neither is in the FTS index.
    @State private var playlists: [PlaylistSummary] = []
    @State private var folders: [Folder] = []

    private enum Kind { case artists, albums, playlists, folders, songs }
    /// The most results of each kind: the best matches, so the list stays short enough to scan.
    private static let limit = 10

    var body: some View {
        let matchingPlaylists = Array(
            playlists.lazy.filter { "\($0.name) \($0.detail ?? "")".matchesSearch(query) }.prefix(Self.limit))
        // Lazily: stops at the last match shown instead of folding every folder name on each keystroke.
        let matchingFolders = Array(
            folders.lazy.filter { $0.name.matchesSearch(query) }.prefix(Self.limit))
        let found =
            (results.map { !$0.artists.isEmpty || !$0.albums.isEmpty || !$0.tracks.isEmpty } ?? false)
            || !matchingPlaylists.isEmpty || !matchingFolders.isEmpty
        List {
            ForEach(order, id: \.self) { kind in
                switch kind {
                case .artists:
                    if let artists = results?.artists, !artists.isEmpty {
                        Section("Artists") { ForEach(artists) { ArtistRow(artist: $0) } }
                    }
                case .albums:
                    if let albums = results?.albums, !albums.isEmpty {
                        Section("Albums") {
                            ForEach(albums) { PlaylistTile(summary: PlaylistSummary($0), layout: .list, inList: true) }
                        }
                    }
                case .playlists:
                    if !matchingPlaylists.isEmpty {
                        Section("Playlists") {
                            ForEach(matchingPlaylists) {
                                PlaylistTile(summary: $0, layout: .list, inList: true, showsKind: true)
                            }
                        }
                    }
                case .folders:
                    if !matchingFolders.isEmpty {
                        Section("Folders") {
                            ForEach(matchingFolders, id: \.self) { FolderTile(folder: $0, layout: .list, inList: true) }
                        }
                    }
                case .songs:
                    if let tracks = results?.tracks, !tracks.isEmpty {
                        Section("Songs") { ForEach(tracks, id: \.blobID) { SongRow(track: $0) } }
                    }
                }
            }
        }
        .overlay {
            if results != nil, !found { ContentUnavailableView.search(text: query) }
        }
        // A new search per keystroke cancels the last one's task: each is a few milliseconds (`make bench`).
        .task(id: [query, "\(app.downloadedOnly)"]) {
            let found = try? await app.scanner?.database.search(
                query, limit: Self.limit, downloadedOnly: app.downloadedOnly)
            guard !Task.isCancelled else { return }  // the next keystroke's search replaces this one
            results = found
        }
        .task(id: [AnyHashable(app.libraryRevision), app.listed]) {
            guard let database = app.scanner?.database else { return }
            let (shelf, all) = (
                (try? await database.listedPlaylists(downloadedOnly: app.downloadedOnly)) ?? [],
                (try? await database.allFolders(downloadedOnly: app.downloadedOnly)) ?? []
            )
            guard !Task.isCancelled else { return }
            (playlists, folders) = (shelf, all)
        }
    }

    /// Artists, albums, playlists, folders, songs; the kind of the shelf searched from first.
    private var order: [Kind] {
        let top: Kind =
            switch first {
            case .playlists: .playlists
            case .artists: .artists
            case .albums: .albums
            case .folders: .folders
            }
        return [top] + [Kind.artists, .albums, .playlists, .folders, .songs].filter { $0 != top }
    }
}

struct ArtistRow: View {
    let artist: Artist

    var body: some View {
        NavigationLink(value: artist) { Self.label(artist) }
    }

    /// Its cover, name and number of albums: in search and on the Artists shelf.
    @MainActor static func label(_ artist: Artist) -> some View {
        HStack(spacing: 12) {
            Cover(
                url: AppDelegate.shared.coverURL(artist.artworkID, thumbnail: true), thumbnail: 48,
                placeholder: "person"
            )
            .frame(width: 48, height: 48)
            .clipShape(.circle)
            VStack(alignment: .leading) {
                Text(artist.name)
                Text("\(artist.albumCount) albums")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            .lineLimit(1)
        }
    }
}

/// A song found by search: plays in its album, from it.
struct SongRow: View {
    let track: Track
    private var app: AppDelegate { .shared }

    var body: some View {
        Button {
            Task { await app.play(found: track) }
        } label: {
            TrackRow(
                title: track.title ?? String(localized: "Untitled"),
                artist: [track.artist, track.album].compactMap(\.self).joined(separator: " · "),
                duration: track.duration, isCurrent: app.isCurrent(track.blobID),
                available: app.canPlay(track.blobID))
        }
        .tint(.primary)
        .contextMenu {
            AddToPlaylistMenu(addition: .tracks([track.blobID]))
            GoToButtons(track: track.blobID)
        }
    }
}
