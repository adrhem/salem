import SalemCore
import SalemLibrary
import SalemPlayback
import SwiftUI

/// The playing track's lyrics (plan D27), following the track while open. Synced lyrics follow its time; a tap on a
/// line plays from it.
struct LyricsView: View {
    let player: PlaybackController
    private var app: AppDelegate { .shared }
    /// The line tapped while paused: the timeline doesn't redraw then, so it's shown from here until playback goes on.
    @State private var tapped: TimeInterval?

    var body: some View {
        let track = player.queue?.current.flatMap(app.track)
        NavigationStack {
            Group {
                switch track.flatMap({ Lyrics(tags: $0.tags) }) {
                case .synced(let lines):
                    // A few times a second while playing, never while paused.
                    TimelineView(.animation(minimumInterval: 0.25, paused: !player.isPlaying)) { _ in
                        SyncedLyrics(
                            lines: lines,
                            current: Lyrics.synced(lines).line(
                                at: player.isPlaying ? player.elapsed : tapped ?? player.elapsed)
                        ) { time in
                            player.seek(to: time)
                            tapped = time
                        }
                    }
                case .plain(let text):
                    ScrollView {
                        Text(text)
                            .font(.title3)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                    }
                case nil:
                    ContentUnavailableView("No Lyrics", systemImage: "quote.bubble")
                }
            }
            .navigationTitle(track?.title ?? String(localized: "Lyrics"))
            .inlineNavigationTitle()
        }
        .onChange(of: player.isPlaying) { tapped = nil }
        .onChange(of: player.queue?.current) { tapped = nil }
    }
}

private struct SyncedLyrics: View {
    let lines: [Lyrics.Line]
    let current: Int?
    let seek: (TimeInterval) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    ForEach(lines.indices, id: \.self) { index in
                        Button {
                            seek(lines[index].time)
                        } label: {
                            Text(lines[index].text.isEmpty ? "♪" : lines[index].text)
                                .font(.title2.bold())
                                .foregroundStyle(index == current ? .primary : .tertiary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(index == current ? .isSelected : [])
                        .accessibilityHint("Plays from this line")
                        .id(index)
                    }
                }
                .padding()
            }
            .onChange(of: current, initial: true) { _, current in
                withAnimation(reduceMotion ? nil : .default) { proxy.scrollTo(current ?? 0, anchor: .center) }
            }
        }
    }
}

/// What played before the current track in this cycle (History, above) and what plays after it (plan D21), in order.
/// It opens on the current track. A tap plays a track now; Play Next brings a played one back; Edit reorders and
/// removes. Changes last until the playlist starts over.
struct UpNextView: View {
    let player: PlaybackController
    private var app: AppDelegate { .shared }
    @State private var tracks: [TrackID: Track] = [:]
    @State private var scrolledToCurrent = false
    @AppStorage(.accentColor) private var accent = Accent.red

    // ponytail: shows the 200 tracks on each side of the current one only; all of a 20,000-track queue would be
    // fetched and diffed on every change. Loading more on scroll would show the rest.
    private static let shown = 200

    var body: some View {
        let upNext = player.queue?.upNext ?? []
        let rows = Array(upNext.prefix(Self.shown))
        // The last ones only, not `played` whole: late in a 20,000-track cycle that's thousands of IDs per update.
        let history =
            player.queue.map { queue in queue.order[..<queue.position].suffix(Self.shown).map { queue.trackIDs[$0] } }
            ?? []
        NavigationStack {
            ScrollViewReader { proxy in
                List {
                    if !history.isEmpty {
                        Section("History") {
                            ForEach(history, id: \.self) { id in
                                Button {
                                    player.jump(to: id)
                                } label: {
                                    if let track = tracks[id] { row(track, isCurrent: false) } else { Text(" ") }
                                }
                                .tint(.primary)
                                .swipeActions(edge: .leading) {
                                    Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
                                        player.playNext(id)
                                    }
                                    .tint(accent.color)
                                }
                                .contextMenu {
                                    Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
                                        player.playNext(id)
                                    }
                                }
                            }
                        }
                    }
                    if let current = player.queue?.current, let track = app.track(current) {
                        Section("Now Playing") { row(track, isCurrent: true).id(Self.currentID) }
                    }
                    upNextSection(rows: rows, total: upNext.count)
                }
                .navigationTitle("Up Next")
                .inlineNavigationTitle()
                .toolbar {
                    // A Mac list reorders by dragging and removes from the context menu.
                    #if os(iOS)
                        if !rows.isEmpty { EditButton() }
                    #endif
                }
                .task(id: history + rows) {
                    tracks = await app.read("Up Next tracks") { try await $0.tracks(history + rows) } ?? [:]
                    // Once the rows above have their real height, so the current track stays at the top.
                    if !scrolledToCurrent {
                        scrolledToCurrent = true
                        proxy.scrollTo(Self.currentID, anchor: .top)
                    }
                }
            }
        }
    }

    private static let currentID = "current"

    private func upNextSection(rows: [TrackID], total: Int) -> some View {
        Section {
            ForEach(rows, id: \.self) { id in
                Button {
                    player.jump(to: id)
                } label: {
                    if let track = tracks[id] { row(track, isCurrent: false) } else { Text(" ") }
                }
                .tint(.primary)
                .contextMenu {
                    if id != rows.first {
                        Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
                            player.playNext(id)
                        }
                    }
                    #if os(macOS)
                        // A Mac list has no swipe to delete.
                        Button("Remove", systemImage: "minus.circle", role: .destructive) {
                            if let index = rows.firstIndex(of: id) { player.removeUpNext([index]) }
                        }
                    #endif
                }
            }
            .onMove { player.moveUpNext($0, to: $1) }
            .onDelete { player.removeUpNext($0) }
        } header: {
            Text(header)
        } footer: {
            // Not visible from the list itself: edits are undone when the playlist starts over.
            VStack(alignment: .leading) {
                if total > rows.count { Text("And \(total - rows.count) more.") }
                Text("Changes last until the playlist starts over.")
            }
        }
    }

    private func row(_ track: Track, isCurrent: Bool) -> some View {
        TrackRow(
            title: track.title ?? String(localized: "Untitled"), artist: track.artist, duration: track.duration,
            isCurrent: isCurrent,
            available: app.canPlay(track.blobID))
    }

    /// "Shuffled · Repeat All", "Least Played First · Repeat All"
    private var header: String {
        let rules = player.rules
        let order =
            !rules.shuffle
            ? String(localized: "In Order")
            : rules.leastPlayedFirst ? String(localized: "Least Played First") : String(localized: "Shuffled")
        return switch rules.repeatMode {
        case .off: order
        case .all: String(localized: "\(order) · Repeat All")
        case .one: String(localized: "\(order) · Repeat One")
        }
    }
}
