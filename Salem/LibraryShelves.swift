import SalemCore
import SalemLibrary
import SwiftUI

/// Most Played first, once anything was played (plan D23), then the playlists added to the shelf (plan D20), the
/// latest played first.
struct PlaylistShelf<Header: View>: View {
    let layout: Layout
    /// Given whether there's anything to show (true until loaded).
    @ViewBuilder let header: (Bool) -> Header
    private var app: AppDelegate { .shared }
    @AppStorage(.mostPlayedPeriod) private var period = PlayPeriod.month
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
            let mostPlayed = await app.read("Most Played summary") {
                try await $0.summary(of: .mostPlayed(period: app.shelfPeriod(picked: period)))
            }
            let loaded =
                await app.read("Listed playlists") { try await $0.listedPlaylists(downloadedOnly: app.downloadedOnly) }
                ?? []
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
            let loaded =
                if let artist {
                    await app.read("Artist albums") {
                        try await $0.albums(by: artist, downloadedOnly: app.downloadedOnly)
                    }
                        ?? []
                } else {
                    await app.read("Albums") { try await $0.albums(order, downloadedOnly: app.downloadedOnly) } ?? []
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
            guard let loaded = await app.read("Artists", { try await $0.artists(downloadedOnly: app.downloadedOnly) }),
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
    @AppStorage(.albumsLayout) private var layout = Layout.grid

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
            let sources =
                await app.read("Sources with files") {
                    try await $0.sourcesWithFiles(downloadedOnly: app.downloadedOnly)
                }
                ?? []
            var (top, loose, named, counted): (Folder?, [FolderContents.Entry], [NamedFolder], [String: Int])
            if sources.count == 1, let id = sources[0].id {
                let folder = Folder(sourceID: id, path: "")
                let contents =
                    await app.read("Top folder") {
                        try await $0.contents(of: folder, downloadedOnly: app.downloadedOnly)
                    }
                    ?? FolderContents()
                top = folder
                loose = contents.tracks
                named = contents.folders.map { NamedFolder(id: folder.appending($0), name: $0) }
                counted =
                    order == .plays
                    ? await app.read("Folder plays") { try await $0.plays(byFolderIn: folder) } ?? [:] : [:]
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
            let found = await app.read("Folder tile") { try await $0.summary(of: .folder(folder)) }
            guard !Task.isCancelled else { return }
            summary = found
        }
    }
}
