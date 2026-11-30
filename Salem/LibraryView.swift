import SalemLibrary
import SwiftUI

/// The folders in Documents, then a folder's tracks, with the player docked at the bottom.
struct LibraryView: View {
    @Environment(AppDelegate.self) private var app
    @State private var showsNowPlaying = false

    var body: some View {
        NavigationStack {
            FolderView(path: "")
                .navigationDestination(for: String.self) { FolderView(path: $0) }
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

/// One folder: its subfolders, then its own tracks. A folder is a playlist (plan D10): Play starts it where it was
/// left, and tapping a track plays the whole folder from that track.
struct FolderView: View {
    let path: String
    @Environment(AppDelegate.self) private var app
    @State private var contents = FolderContents()

    var body: some View {
        List {
            Section {
                ForEach(contents.folders, id: \.self) { name in
                    NavigationLink(value: path.isEmpty ? name : "\(path)/\(name)") {
                        Label(name, systemImage: "folder")
                    }
                }
            }
            Section {
                ForEach(contents.tracks) { entry in
                    Button {
                        app.player?.play(contents.playlist, in: .folder(path: path), startingAt: entry.track.blobID)
                    } label: {
                        TrackRow(entry: entry, isCurrent: app.player?.queue?.current == entry.track.blobID)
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
        .navigationTitle(path.isEmpty ? "Salem" : URL(filePath: path).lastPathComponent)
        .toolbar {
            if !contents.playlist.isEmpty {
                Button("Play", systemImage: "play.fill") {
                    app.player?.play(contents.playlist, in: .folder(path: path))
                }
            }
        }
        .refreshable { await app.refresh() }
        .task(id: app.libraryRevision) {
            contents = (try? await app.scanner?.database.contents(of: path)) ?? FolderContents()
        }
    }
}

struct TrackRow: View {
    let entry: FolderContents.Entry
    let isCurrent: Bool

    var body: some View {
        HStack {
            VStack(alignment: .leading) {
                Text(entry.title)
                if let artist = entry.track.artist {
                    Text(artist).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Spacer()
            if isCurrent {
                Image(systemName: "speaker.wave.2.fill")
                    .foregroundStyle(.tint)
                    .accessibilityLabel("Now playing")
            }
            Text(Duration.seconds(entry.track.duration).formatted(.time(pattern: .minuteSecond)))
                .monospacedDigit()
                .foregroundStyle(.secondary)
        }
        .lineLimit(1)
    }
}
