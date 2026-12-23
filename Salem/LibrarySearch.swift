import SalemCore
import SalemLibrary
import SwiftUI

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
            let found = await app.read("Search") {
                try await $0.search(query, limit: Self.limit, downloadedOnly: app.downloadedOnly)
            }
            guard !Task.isCancelled else { return }  // the next keystroke's search replaces this one
            results = found
        }
        .task(id: [AnyHashable(app.libraryRevision), app.listed]) {
            let shelf =
                await app.read("Search playlists") { try await $0.listedPlaylists(downloadedOnly: app.downloadedOnly) }
                ?? []
            let all =
                await app.read("Search folders") { try await $0.allFolders(downloadedOnly: app.downloadedOnly) } ?? []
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
