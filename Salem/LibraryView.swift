import SalemCore
import SalemLibrary
import SwiftUI

/// The Library tab: playlists played, albums and folders, and search over all of it. Every playlist screen is reached
/// by its `PlaylistSource`.
struct LibraryView: View {
    var body: some View {
        NavigationStack {
            LibraryHome()
                .navigationDestination(for: PlaylistSource.self) { source in
                    switch source {
                    case .folder(let path): FolderView(path: path)
                    case .album(let id): AlbumView(id: id)
                    case .custom: EmptyView()  // Phase 5
                    }
                }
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

/// The library's top: one of three shelves, picked at the top and remembered; search replaces it while typing.
struct LibraryHome: View {
    enum Shelf: String, CaseIterable {
        case playlists = "Playlists"
        case albums = "Albums"
        case folders = "Folders"
    }

    @AppStorage("librarySection") private var shelf = Shelf.playlists
    @AppStorage("layout.playlists") private var playlistsLayout = Layout.grid
    @AppStorage("layout.albums") private var albumsLayout = Layout.grid
    @AppStorage("layout.folders") private var foldersLayout = Layout.list
    @State private var query = ""

    var body: some View {
        Group {
            if !query.isEmpty {
                SearchResultsList(query: query)
            } else {
                switch shelf {
                case .playlists: RecentlyPlayedShelf(layout: playlistsLayout)
                case .albums: AlbumShelf(layout: albumsLayout)
                case .folders: FolderShelf(layout: foldersLayout)
                }
            }
        }
        .navigationTitle("Library")
        .searchable(
            text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "Titles, artists, albums"
        )
        // A bar, not an inset: content scrolling under it gets the same edge blur as under the navigation bar.
        .safeAreaBar(edge: .top) {
            if query.isEmpty {
                Picker("Show", selection: $shelf) {
                    ForEach(Shelf.allCases, id: \.self) { Text($0.rawValue) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.bottom, 8)
            }
        }
        .toolbar {
            if query.isEmpty {
                let layout = layout
                Button(
                    layout.wrappedValue == .grid ? "Show as List" : "Show as Grid",
                    systemImage: layout.wrappedValue == .grid ? "list.bullet" : "square.grid.2x2"
                ) {
                    withAnimation { layout.wrappedValue = layout.wrappedValue == .grid ? .list : .grid }
                }
            }
        }
    }

    /// The layout of the shelf showing.
    private var layout: Binding<Layout> {
        switch shelf {
        case .playlists: $playlistsLayout
        case .albums: $albumsLayout
        case .folders: $foldersLayout
        }
    }
}

/// Playlists as a list or a grid of covers. Both are lazy: a row or cell is built when it scrolls near the screen,
/// and its cover is decoded then, off the main thread, and dropped when it leaves (`Cover`), so scrolling costs the
/// same with 20 albums or 2,000 (plan D16).
struct CoverCollection<Data: RandomAccessCollection, Tile: View, Footer: View>: View
where Data.Element: Identifiable {
    let layout: Layout
    let data: Data
    @ViewBuilder let tile: (Data.Element) -> Tile
    @ViewBuilder var footer: () -> Footer

    var body: some View {
        switch layout {
        case .list:
            List {
                Section { ForEach(data, content: tile) }
                footer()
            }
        case .grid:
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 16, alignment: .top)], spacing: 20) {
                    ForEach(data, content: tile)
                }
                .padding(.horizontal)
                LazyVStack(alignment: .leading, spacing: 12) { footer() }
                    .padding()
            }
        }
    }
}

extension CoverCollection where Footer == EmptyView {
    init(layout: Layout, data: Data, @ViewBuilder tile: @escaping (Data.Element) -> Tile) {
        self.init(layout: layout, data: data, tile: tile, footer: { EmptyView() })
    }
}

/// A playlist as a row or as a cell, opening its screen. The one playing has its name in the accent color.
struct PlaylistTile: View {
    let summary: PlaylistSummary
    let layout: Layout
    /// The cover's stand-in while there's none.
    var placeholder = "music.note"
    @Environment(AppDelegate.self) private var app

    var body: some View {
        let link = NavigationLink(value: summary.source) {
            switch layout {
            case .list: row
            case .grid: cell
            }
        }
        if layout == .grid { link.buttonStyle(.plain) } else { link }
    }

    private var isPlaying: Bool { app.player?.playlist?.source == summary.source }

    private var row: some View {
        HStack(spacing: 12) {
            Cover(url: app.coverURL(summary.artworkID, thumbnail: true), thumbnail: 48, placeholder: placeholder)
                .frame(width: 48, height: 48)
                .clipShape(.rect(cornerRadius: 6))
            VStack(alignment: .leading) {
                Text(summary.title).foregroundStyle(isPlaying ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
                if let subtitle = summary.subtitle {
                    Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            Spacer()
            if isPlaying { PlayingIndicator() }
        }
    }

    private var cell: some View {
        VStack(alignment: .leading, spacing: 2) {
            Cover(url: app.coverURL(summary.artworkID, thumbnail: true), thumbnail: 200, placeholder: placeholder)
                .clipShape(.rect(cornerRadius: 10))
                .overlay(alignment: .bottomTrailing) {
                    if isPlaying {
                        PlayingIndicator().padding(6).background(.regularMaterial, in: .circle).padding(6)
                    }
                }
                .padding(.bottom, 6)
            Text(summary.title).font(.subheadline.weight(.semibold))
                .foregroundStyle(isPlaying ? AnyShapeStyle(.tint) : AnyShapeStyle(.primary))
            Text(summary.subtitle ?? " ").font(.footnote).foregroundStyle(.secondary)
        }
        .lineLimit(1)
        .contentShape(.rect)
    }
}

/// Marks what's playing: animated while it plays. The accent is read directly, not from `.tint`: track rows are
/// buttons tinted `.primary` so their text isn't all in the accent.
struct PlayingIndicator: View {
    @Environment(AppDelegate.self) private var app
    @AppStorage(Accent.key) private var accent = Accent.red

    var body: some View {
        Image(systemName: "waveform")
            .foregroundStyle(accent.color)
            .symbolEffect(.variableColor.iterative, isActive: app.player?.isPlaying ?? false)
            .accessibilityLabel("Now playing")
    }
}

/// The playlists played, the latest first.
struct RecentlyPlayedShelf: View {
    let layout: Layout
    @Environment(AppDelegate.self) private var app
    @State private var playlists: [PlaylistSummary] = []

    var body: some View {
        CoverCollection(layout: layout, data: playlists) { PlaylistTile(summary: $0, layout: layout) }
            .overlay {
                if playlists.isEmpty {
                    ContentUnavailableView(
                        "Nothing played yet", systemImage: "music.note.list",
                        description: Text("Folders and albums you play show up here, the latest first."))
                }
            }
            .refreshable { await app.refresh() }
            // Again when a scan changed the library or another playlist starts playing.
            .task(id: [app.libraryRevision, app.player?.playlist?.id.map(Int.init) ?? -1]) {
                playlists = (try? await app.scanner?.database.recentlyPlayed()) ?? []
            }
    }
}

struct AlbumShelf: View {
    let layout: Layout
    @Environment(AppDelegate.self) private var app
    @State private var albums: [Album] = []

    var body: some View {
        CoverCollection(layout: layout, data: albums) { PlaylistTile(summary: PlaylistSummary($0), layout: layout) }
            .refreshable { await app.refresh() }
            .task(id: app.libraryRevision) {
                albums = (try? await app.scanner?.database.albums()) ?? []
            }
    }
}

/// The folders at the top of Documents, then the files loose there.
struct FolderShelf: View {
    let layout: Layout
    @Environment(AppDelegate.self) private var app
    @State private var contents = FolderContents()

    var body: some View {
        CoverCollection(layout: layout, data: contents.folders.map(FolderName.init)) { folder in
            FolderTile(path: folder.id, layout: layout)
        } footer: {
            TrackList(folder: "", entries: contents.tracks)
        }
        .overlay {
            if contents.folders.isEmpty, contents.tracks.isEmpty {
                ContentUnavailableView(
                    "No music yet", systemImage: "music.note",
                    description: Text("Copy album folders into Salem (see Sources), then pull to refresh."))
            }
        }
        .refreshable { await app.refresh() }
        .task(id: app.libraryRevision) {
            contents = (try? await app.scanner?.database.contents(of: "")) ?? FolderContents()
        }
    }

    struct FolderName: Identifiable {
        let id: String
    }
}

/// A folder's tile, its cover looked up only once it's near the screen.
struct FolderTile: View {
    let path: String
    let layout: Layout
    @Environment(AppDelegate.self) private var app
    @State private var summary: PlaylistSummary?

    var body: some View {
        PlaylistTile(
            summary: summary
                ?? PlaylistSummary(source: .folder(path: path), title: URL(filePath: path).lastPathComponent),
            layout: layout, placeholder: "folder"
        )
        .task(id: app.libraryRevision) {
            summary = try? await app.scanner?.database.summary(of: .folder(path: path))
        }
    }
}

/// Tracks loose in a folder: a tap plays the folder from that track.
struct TrackList: View {
    let folder: String
    let entries: [FolderContents.Entry]
    @Environment(AppDelegate.self) private var app

    var body: some View {
        Section {
            ForEach(entries) { entry in
                Button {
                    Task { await app.play(.folder(path: folder), startingAt: entry.track.blobID) }
                } label: {
                    TrackRow(
                        title: entry.title, artist: entry.track.artist, duration: entry.track.duration,
                        isCurrent: app.player?.queue?.current == entry.track.blobID)
                }
                .tint(.primary)
            }
        }
    }
}

/// What a search finds as you type: albums, then songs. A song plays in its album.
struct SearchResultsList: View {
    let query: String
    @Environment(AppDelegate.self) private var app
    @State private var results: SearchResults?

    var body: some View {
        List {
            if let results, !results.albums.isEmpty {
                Section("Albums") {
                    ForEach(results.albums) { PlaylistTile(summary: PlaylistSummary($0), layout: .list) }
                }
            }
            if let results, !results.tracks.isEmpty {
                Section("Songs") {
                    ForEach(results.tracks, id: \.blobID) { track in
                        Button {
                            Task { await app.play(found: track) }
                        } label: {
                            TrackRow(
                                title: track.title ?? "Untitled",
                                artist: [track.artist, track.album].compactMap(\.self).joined(separator: " · "),
                                duration: track.duration, isCurrent: app.player?.queue?.current == track.blobID)
                        }
                        .tint(.primary)
                    }
                }
            }
        }
        .overlay {
            if let results, results.albums.isEmpty, results.tracks.isEmpty {
                ContentUnavailableView.search(text: query)
            }
        }
        // A new search per keystroke cancels the last one's task: each is a few milliseconds (`make bench`).
        .task(id: query) {
            results = try? await app.scanner?.database.search(query)
        }
    }
}
