import SalemCore
import SalemLibrary
import SwiftUI

/// A folder as a playlist (plan D10): its subfolders, then its own tracks. Tapping a track plays the folder from it.
struct FolderView: View {
    let path: String
    @Environment(AppDelegate.self) private var app
    @State private var contents = FolderContents()
    @State private var summary: PlaylistSummary?
    @State private var rules = PlaybackRules.appDefaults

    var body: some View {
        let title = summary?.title ?? URL(filePath: path).lastPathComponent  // "All Music" for the top
        let count = contents.trackIDs(includeSubfolders: rules.includeSubfolders).count
        List {
            Section {
                PlaylistHeader(
                    source: .folder(path: path), title: title, subtitle: summary?.subtitle,
                    details: count == 1 ? "1 track" : "\(count) tracks", artworkID: summary?.artworkID,
                    placeholder: "folder", canPlay: count > 0)
            }
            Section {
                ForEach(contents.folders, id: \.self) { name in
                    FolderTile(path: path.isEmpty ? name : "\(path)/\(name)", layout: .list, inList: true)
                }
            }
            TrackList(folder: path, entries: contents.tracks)
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(.hidden, for: .tabBar)  // a playlist gets the whole screen; the mini player stays
        .toolbar { RulesButton(source: .folder(path: path), title: title) }
        .refreshable { await app.refresh() }
        .task(id: [app.libraryRevision, app.rulesRevision]) {
            guard let database = app.scanner?.database else { return }
            let loaded = (try? await database.contents(of: path)) ?? FolderContents()
            let found = try? await database.summary(of: .folder(path: path))
            guard !Task.isCancelled else { return }  // a newer load replaces this one: keep what's shown
            (contents, summary) = (loaded, found)
            rules = (try? database.savedPlaylist(for: .folder(path: path)))?.rules ?? .appDefaults
        }
    }
}

/// An album as a playlist (plan D10, D14): its tracks in disc and track order.
struct AlbumView: View {
    let id: AlbumID
    @Environment(AppDelegate.self) private var app
    @State private var album: Album?
    @State private var artist: Artist?
    @State private var showsArtist = false
    @State private var tracks: [Track] = []

    var body: some View {
        List {
            if let album {
                Section {
                    PlaylistHeader(
                        source: .album(id: id), title: album.title, subtitle: album.artist,
                        showArtist: artist.map { _ in { showsArtist = true } },
                        details: details(album), artworkID: album.artworkID, canPlay: !tracks.isEmpty)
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
        // On the List, not in its row: a destination inside a lazy container can be lost.
        .navigationDestination(isPresented: $showsArtist) { artist.map(ArtistView.init) }
        .navigationTitle(album?.title ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbarVisibility(.hidden, for: .tabBar)  // a playlist gets the whole screen; the mini player stays
        .toolbar { RulesButton(source: .album(id: id), title: album?.title ?? "") }
        .task(id: app.libraryRevision) {
            let found = try? await app.scanner?.database.album(id)
            let foundArtist = try? await app.scanner?.database.artist(of: id)
            let loaded = (try? await app.scanner?.database.tracks(of: id)) ?? []
            guard !Task.isCancelled else { return }
            (album, artist, tracks) = (found, foundArtist, loaded)
        }
    }

    /// "1973 · 10 tracks · 43 min"
    private func details(_ album: Album) -> String {
        let length = Duration.seconds(album.duration)
            .formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
        let tracks = album.trackCount == 1 ? "1 track" : "\(album.trackCount) tracks"
        return [album.year.map(String.init), tracks, length].compactMap(\.self).joined(separator: " · ")
    }
}

/// The top of a playlist screen: a large cover, its name, and Play (Resume when it picks up where it was left) and
/// Shuffle (a new cycle, reshuffled).
struct PlaylistHeader: View {
    let source: PlaylistSource
    let title: String
    let subtitle: String?
    /// What tapping the subtitle does: an album's artist opens their albums. Nil leaves it plain text.
    var showArtist: (() -> Void)?
    let details: String
    let artworkID: String?
    var placeholder = "music.note"
    let canPlay: Bool
    @Environment(AppDelegate.self) private var app
    @State private var resumes = false
    @State private var showsCover = false

    var body: some View {
        VStack(spacing: 6) {
            // Borderless: in a List row, only the cover itself takes the tap.
            Button {
                showsCover = true
            } label: {
                Cover(url: app.coverURL(artworkID), placeholder: placeholder)
                    .frame(maxWidth: 240)
                    .clipShape(.rect(cornerRadius: 12))
                    .shadow(color: .black.opacity(0.2), radius: 12, y: 6)
            }
            .buttonStyle(.borderless)
            .disabled(artworkID == nil)
            .accessibilityLabel("Show Cover")
            .coverViewer(app.coverURL(artworkID), isPresented: $showsCover)
            .padding(.bottom, 10)
            Text(title).font(.title2.bold())
            if let subtitle, let showArtist {
                // A button, not a link: a NavigationLink in a List row turns the whole row into the link.
                Button(subtitle, action: showArtist)
                    .font(.title3)
                    .buttonStyle(.borderless)
                    .accessibilityHint("Shows their albums")
            } else if let subtitle {
                Text(subtitle).font(.title3).foregroundStyle(.tint)
            }
            Text(details).font(.footnote).foregroundStyle(.secondary)
            if canPlay {
                HStack(spacing: 12) {
                    Button {
                        Task { await app.play(source) }
                    } label: {
                        // White like the title: left alone, the symbol takes the button's own color and vanishes.
                        Label(resumes ? "Resume" : "Play", systemImage: "play.fill")
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    Button {
                        Task { await app.shuffle(source) }
                    } label: {
                        Label("Shuffle", systemImage: "shuffle").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
                .controlSize(.large)
                .bold()
                .padding(.top, 10)
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        .listRowBackground(Color.clear)
        .listRowInsets(.init(top: 8, leading: 0, bottom: 8, trailing: 0))
        // Again after the rules change (onReturn) and when another playlist starts playing.
        .task(id: [app.rulesRevision, app.player?.playlist?.source == source ? 1 : 0]) {
            resumes = app.resumes(source)
        }
    }
}

/// Opens a playlist's rules sheet.
struct RulesButton: View {
    let source: PlaylistSource
    let title: String
    @State private var showsRules = false

    var body: some View {
        Button("Rules", systemImage: "slider.horizontal.3") { showsRules = true }
            .sheet(isPresented: $showsRules) {
                RulesSheet(source: source, title: title)
                    .presentationDetents([.medium, .large])
            }
    }
}

/// A track: its number (an animated mark while it's the current one), title, artist when it differs, and length.
struct TrackRow: View {
    var number: Int?
    let title: String
    let artist: String?
    let duration: TimeInterval
    let isCurrent: Bool
    @AppStorage(Accent.key) private var accent = Accent.red

    var body: some View {
        HStack(spacing: 12) {
            if isCurrent {
                PlayingIndicator().frame(minWidth: 24)
            } else if let number {
                Text("\(number)").monospacedDigit().foregroundStyle(.secondary).frame(minWidth: 24)
            }
            VStack(alignment: .leading) {
                Text(title).foregroundStyle(isCurrent ? accent.color : .primary)
                if let artist, !artist.isEmpty {
                    Text(artist).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Text(Duration.seconds(duration).formatted(.time(pattern: .minuteSecond)))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .lineLimit(1)
    }
}
