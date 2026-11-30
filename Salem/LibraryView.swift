import SalemCore
import SalemLibrary
import SwiftUI

/// The library: playlists played, albums and folders, with the player docked at the bottom. Every playlist screen is
/// reached by its `PlaylistSource`.
struct LibraryView: View {
    @Environment(AppDelegate.self) private var app
    @State private var showsNowPlaying = false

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
        .safeAreaInset(edge: .bottom) {
            if let player = app.player, player.queue?.current != nil {
                MiniPlayer(player: player) { showsNowPlaying = true }
            }
        }
        .sheet(isPresented: $showsNowPlaying) {
            NowPlayingView()
        }
    }
}

/// The library's top: one of its three lists, picked at the top and remembered.
struct LibraryHome: View {
    enum Shelf: String, CaseIterable {
        case playlists = "Playlists"
        case albums = "Albums"
        case folders = "Folders"
    }

    @AppStorage("librarySection") private var shelf = Shelf.playlists
    @State private var showsSettings = false

    var body: some View {
        Group {
            switch shelf {
            case .playlists: RecentlyPlayedList()
            case .albums: AlbumList()
            case .folders: FolderList(path: "")
            }
        }
        .navigationTitle("Library")
        .safeAreaInset(edge: .top) {
            Picker("Show", selection: $shelf) {
                ForEach(Shelf.allCases, id: \.self) { Text($0.rawValue) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
        }
        .toolbar {
            Button("Settings", systemImage: "gear") { showsSettings = true }
        }
        .sheet(isPresented: $showsSettings) {
            NavigationStack { SettingsView() }
        }
    }
}

/// The playlists played, the latest first.
struct RecentlyPlayedList: View {
    @Environment(AppDelegate.self) private var app
    @State private var playlists: [PlaylistSummary] = []

    var body: some View {
        List(playlists) { playlist in
            NavigationLink(value: playlist.source) {
                PlaylistRow(title: playlist.title, subtitle: playlist.subtitle, artworkID: playlist.artworkID)
            }
        }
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

struct AlbumList: View {
    @Environment(AppDelegate.self) private var app
    @State private var albums: [Album] = []

    var body: some View {
        List(albums) { album in
            NavigationLink(value: PlaylistSource.album(id: album.id)) {
                PlaylistRow(title: album.title, subtitle: album.artist, artworkID: album.artworkID)
            }
        }
        .refreshable { await app.refresh() }
        .task(id: app.libraryRevision) {
            albums = (try? await app.scanner?.database.albums()) ?? []
        }
    }
}

/// A row with the cover's thumbnail on the left.
struct PlaylistRow: View {
    let title: String
    let subtitle: String?
    let artworkID: String?
    @Environment(AppDelegate.self) private var app

    var body: some View {
        HStack(spacing: 12) {
            Cover(url: app.coverURL(artworkID, thumbnail: true), thumbnail: 48)
                .frame(width: 48, height: 48)
                .clipShape(.rect(cornerRadius: 6))
            VStack(alignment: .leading) {
                Text(title)
                if let subtitle {
                    Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
        }
    }
}

/// A folder as its own screen: its playlist's rules and Play in the toolbar (plan D10).
struct FolderView: View {
    let path: String

    var body: some View {
        let title = URL(filePath: path).lastPathComponent
        FolderList(path: path)
            .navigationTitle(title)
            .toolbar {
                ToolbarItemGroup { PlaylistActions(source: .folder(path: path), title: title) }
            }
    }
}

/// One folder: its subfolders, then its own tracks. Tapping a track plays the folder from that track.
struct FolderList: View {
    let path: String
    @Environment(AppDelegate.self) private var app
    @State private var contents = FolderContents()

    var body: some View {
        List {
            Section {
                ForEach(contents.folders, id: \.self) { name in
                    NavigationLink(value: PlaylistSource.folder(path: path.isEmpty ? name : "\(path)/\(name)")) {
                        Label(name, systemImage: "folder")
                    }
                }
            }
            Section {
                ForEach(contents.tracks) { entry in
                    Button {
                        Task { await app.play(.folder(path: path), startingAt: entry.track.blobID) }
                    } label: {
                        TrackRow(
                            title: entry.title, artist: entry.track.artist, duration: entry.track.duration,
                            isCurrent: app.player?.queue?.current == entry.track.blobID)
                    }
                    .tint(.primary)
                }
            }
        }
        .overlay {
            if path.isEmpty, contents.folders.isEmpty, contents.tracks.isEmpty {
                ContentUnavailableView(
                    "No music yet", systemImage: "music.note",
                    description: Text(
                        "Copy album folders into Salem with Finder or the Files app, then pull to refresh."))
            }
        }
        .refreshable { await app.refresh() }
        .task(id: app.libraryRevision) {
            contents = (try? await app.scanner?.database.contents(of: path)) ?? FolderContents()
        }
    }
}

/// An album as a playlist (plan D10, D14): its tracks in disc and track order.
struct AlbumView: View {
    let id: AlbumID
    @Environment(AppDelegate.self) private var app
    @State private var album: Album?
    @State private var tracks: [Track] = []

    var body: some View {
        List {
            if let album {
                Section {
                    VStack(spacing: 8) {
                        Cover(url: app.coverURL(album.artworkID))
                            .frame(maxWidth: 280)
                            .clipShape(.rect(cornerRadius: 10))
                        Text(album.title).font(.title2.bold())
                        if let artist = album.artist { Text(artist).foregroundStyle(.secondary) }
                        Text(details(album)).font(.footnote).foregroundStyle(.secondary)
                    }
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity)
                    .listRowBackground(Color.clear)
                }
            }
            Section {
                ForEach(tracks, id: \.blobID) { track in
                    Button {
                        Task { await app.play(.album(id: id), startingAt: track.blobID) }
                    } label: {
                        TrackRow(
                            number: track.trackNumber, title: track.title ?? "Untitled",
                            artist: track.artist == album?.artist ? nil : track.artist, duration: track.duration,
                            isCurrent: app.player?.queue?.current == track.blobID)
                    }
                    .tint(.primary)
                }
            }
        }
        .navigationTitle(album?.title ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup { PlaylistActions(source: .album(id: id), title: album?.title ?? "") }
        }
        .task(id: app.libraryRevision) {
            album = try? await app.scanner?.database.album(id)
            tracks = (try? await app.scanner?.database.tracks(of: id)) ?? []
        }
    }

    /// "1973 · 10 tracks · 43 min"
    private func details(_ album: Album) -> String {
        let minutes = Duration.seconds(album.duration).formatted(
            .units(allowed: [.hours, .minutes], width: .abbreviated))
        return [album.year.map(String.init), "\(album.trackCount) tracks", minutes].compactMap(\.self)
            .joined(separator: " · ")
    }
}

struct TrackRow: View {
    var number: Int?
    let title: String
    let artist: String?
    let duration: TimeInterval
    let isCurrent: Bool

    var body: some View {
        HStack {
            if let number {
                Text("\(number)").monospacedDigit().foregroundStyle(.secondary).frame(
                    minWidth: 24, alignment: .trailing)
            }
            VStack(alignment: .leading) {
                Text(title)
                if let artist {
                    Text(artist).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if isCurrent {
                Image(systemName: "speaker.wave.2.fill")
                    .foregroundStyle(.tint)
                    .accessibilityLabel("Now playing")
            }
            Text(Duration.seconds(duration).formatted(.time(pattern: .minuteSecond)))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .lineLimit(1)
    }
}
