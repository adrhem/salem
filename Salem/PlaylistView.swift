import SalemCore
import SalemLibrary
import SwiftUI

/// A folder as a playlist (plan D10): its subfolders, then its own tracks. Shuffled, the tracks are every one it plays
/// (subfolders included), in the order they play; found by a search, every one it plays that matches. Tapping a track
/// plays the folder from it.
struct FolderView: View {
    let folder: Folder
    private var app: AppDelegate { .shared }
    @State private var contents = FolderContents()
    @State private var summary: PlaylistSummary?
    @State private var rules = PlaybackRules.appDefaults
    /// Every track under the folder, loaded only when it's listed shuffled or searched, with subfolders.
    @State private var allEntries: [FolderContents.Entry]?
    @State private var savedQueue: QueueState?
    @State private var query = ""
    /// In Documents, "On This Mac": the Mac shows it in Finder.
    @State private var isOnThisDevice = false

    private var playingHere: Bool { app.player?.playlist?.source == .folder(folder) }

    var body: some View {
        let queue = app.shownQueue(of: .folder(folder), saved: savedQueue)
        let title = summary?.name ?? folder.name  // the source's name for its top
        let count = contents.trackIDs(includeSubfolders: rules.includeSubfolders).count
        let searching = !query.allSatisfy(\.isWhitespace)
        // Shuffled or searched: every track it plays; else its own, under its subfolders.
        let entries = (queue != nil || searching ? allEntries : nil) ?? contents.tracks
        let found = entries.filter { $0.track.isFound(by: query, title: $0.title, extra: $0.subfolder(under: folder)) }
        Group {
            #if os(macOS)
                // A table for its tracks where no subfolders show above them (an album's folder, a search); with
                // subfolders, the list as on iOS.
                // ponytail: a table can't sit in a list, so a folder with both lists its tracks as rows; a table
                // under a grid of its subfolders would need its own scrolling.
                if contents.folders.isEmpty || searching {
                    VStack(spacing: 0) {
                        if !searching {
                            PlaylistHeader(
                                source: .folder(folder), title: title, subtitle: summary?.detail,
                                details: String(localized: "\(count) tracks"),
                                artworkIDs: summary?.artworkIDs ?? [], placeholder: "folder", canPlay: count > 0)
                        }
                        let shown = queue.map { $0.inPlayOrder(found) { app.playerID($0.track.blobID) } } ?? found
                        let played = Set(queue?.played ?? [])
                        TrackTable(
                            rows: Self.once(shown).enumerated().map { index, entry in
                                TrackTable.Row(
                                    id: entry.track.blobID, number: index + 1, track: entry.track, title: entry.title,
                                    played: played.contains(app.playerID(entry.track.blobID)),
                                    detail: entry.subfolder(under: folder))
                            },
                            source: .folder(folder),
                            detailTitle: shown.contains { $0.subfolder(under: folder) != nil } ? "Folder" : nil)
                    }
                } else {
                    list(title: title, count: count, found: found, searching: searching, queue: queue)
                }
            #else
                list(title: title, count: count, found: found, searching: searching, queue: queue)
            #endif
        }
        .findInPlaylist(
            $query, noResults: searching && found.isEmpty && (allEntries != nil || !rules.includeSubfolders)
        )
        .navigationTitle(title)
        .inlineNavigationTitle()
        .hidesTabBar()  // a playlist gets the whole screen; the mini player stays
        .toolbar {
            DefaultToolbarItem(kind: .search, placement: .trailing)  // Find first, then Rules, then ···
            ToolbarItemGroup(placement: .trailing) {
                RulesButton(source: .folder(folder), title: title)
                Menu("More", systemImage: "ellipsis") {
                    AddToPlaylistMenu(addition: .playlist(.folder(folder)))
                    KeepDownloadedToggle(source: .folder(folder))
                    if isOnThisDevice {
                        ShowInFinderButton(url: URL.documentsDirectory.appending(path: folder.path))
                    }
                }
            }
        }
        .refreshable { await app.refresh() }
        // Again when it starts or stops playing: its saved queue is what's shown then.
        .task(id: [app.libraryRevision, app.rulesRevision, playingHere ? 1 : 0]) {
            let loaded =
                await app.read("Folder contents") {
                    try await $0.contents(of: folder, downloadedOnly: app.downloadedOnly)
                }
                ?? FolderContents()
            let found = await app.read("Folder summary") { try await $0.summary(of: .folder(folder)) }
            let rules = app.read("Folder rules") { try $0.savedPlaylist(for: .folder(folder)) }?.rules ?? .appDefaults
            let saved = await app.savedShuffledQueue(of: .folder(folder))
            let local = await app.read("Folder source") { try await $0.source(folder.sourceID) }?.kind == .documents
            guard !Task.isCancelled else { return }  // a newer load replaces this one: keep what's shown
            (contents, summary, self.rules, savedQueue, isOnThisDevice) = (loaded, found, rules, saved, local)
        }
        // Shuffled (also from Now Playing) or searched, with subfolders: every track it plays. Kept once loaded, so
        // ending a search or shuffle doesn't load them again; a library change while unused reloads them when needed.
        .task(id: [app.libraryRevision, (queue != nil || searching) && rules.includeSubfolders ? 1 : 0]) {
            guard (queue != nil || searching) && rules.includeSubfolders else { return }
            let all = await app.read("Folder entries") { try await $0.entries(under: folder) }?.filter {
                app.lists($0.track.blobID)
            }
            guard !Task.isCancelled else { return }
            allEntries = all
        }
    }

    #if os(macOS)
        /// Each file once: two identical copies in a folder are one track (plan D8), and a table's rows need their
        /// own IDs. It plays once anyway.
        private static func once(_ entries: [FolderContents.Entry]) -> [FolderContents.Entry] {
            var seen = Set<TrackID>()
            return entries.filter { seen.insert($0.track.blobID).inserted }
        }
    #endif

    /// Its subfolders, then its tracks.
    private func list(
        title: String, count: Int, found: [FolderContents.Entry], searching: Bool, queue: QueueState?
    ) -> some View {
        List {
            // Searching: only the tracks found.
            if !searching {
                Section {
                    PlaylistHeader(
                        source: .folder(folder), title: title, subtitle: summary?.detail,
                        details: String(localized: "\(count) tracks"), artworkIDs: summary?.artworkIDs ?? [],
                        placeholder: "folder", canPlay: count > 0)
                }
                Section {
                    ForEach(contents.folders, id: \.self) { name in
                        FolderTile(folder: folder.appending(name), layout: .list, inList: true)
                    }
                }
            }
            TrackList(folder: folder, entries: found, queue: queue)
        }
    }
}

/// An album as a playlist (plan D10, D14): its tracks in disc and track order, or in the order they play when
/// shuffled.
struct AlbumView: View {
    let id: AlbumID
    private var app: AppDelegate { .shared }
    @Environment(Navigation.self) private var navigation
    @State private var album: Album?
    @State private var artist: Artist?
    @State private var tracks: [Track] = []
    @State private var savedQueue: QueueState?
    @State private var query = ""

    var body: some View {
        let queue = app.shownQueue(of: .album(id: id), saved: savedQueue)
        let played = Set(queue?.played ?? [])
        let searching = !query.allSatisfy(\.isWhitespace)
        let found = tracks.filter { $0.isFound(by: query) }
        let shown = queue?.inPlayOrder(found, id: { app.playerID($0.blobID) }) ?? found
        Group {
            #if os(macOS)
                VStack(spacing: 0) {
                    if let album, !searching { header(album) }  // searching: only the tracks found
                    TrackTable(
                        rows: shown.map {
                            TrackTable.Row(
                                id: $0.blobID, number: $0.trackNumber, track: $0,
                                played: played.contains(app.playerID($0.blobID)))
                        },
                        source: .album(id: id))
                }
            #else
                List {
                    if let album, !searching {  // searching: only the tracks found
                        Section { header(album) }
                    }
                    Section {
                        ForEach(shown, id: \.blobID) { track in
                            Button {
                                Task { await app.play(.album(id: id), startingAt: track.blobID) }
                            } label: {
                                TrackRow(
                                    number: track.trackNumber, title: track.title ?? String(localized: "Untitled"),
                                    artist: track.artist == album?.artist ? nil : track.artist,
                                    duration: track.duration,
                                    isCurrent: app.isCurrent(track.blobID),
                                    played: played.contains(app.playerID(track.blobID)),
                                    available: app.canPlay(track.blobID)
                                )
                            }
                            .tint(.primary)
                            .contextMenu {
                                PlayNextButton(source: .album(id: id), track: track.blobID)
                                AddToPlaylistMenu(addition: .tracks([track.blobID]))
                                GoToButtons(track: track.blobID, source: .album(id: id))
                            }
                        }
                    }
                }
            #endif
        }
        .findInPlaylist($query, noResults: found.isEmpty && !tracks.isEmpty)
        .navigationTitle(album?.title ?? "")
        .inlineNavigationTitle()
        .hidesTabBar()  // a playlist gets the whole screen; the mini player stays
        .toolbar {
            DefaultToolbarItem(kind: .search, placement: .trailing)  // Find first, then Rules, then ···
            ToolbarItemGroup(placement: .trailing) {
                RulesButton(source: .album(id: id), title: album?.title ?? "")
                Menu("More", systemImage: "ellipsis") {
                    AddToPlaylistMenu(addition: .playlist(.album(id: id)))
                    KeepDownloadedToggle(source: .album(id: id))
                }
            }
        }
        // Again when it starts or stops playing: its saved queue is what's shown then.
        .task(id: [app.libraryRevision, app.rulesRevision, app.player?.playlist?.source == .album(id: id) ? 1 : 0]) {
            let found = await app.read("Album") { try await $0.album(id, downloadedOnly: app.downloadedOnly) }
            let foundArtist = await app.read("Album artist") { try await $0.artist(of: id) }
            let loaded = (await app.read("Album tracks") { try await $0.tracks(of: id) } ?? []).filter {
                app.lists($0.blobID)
            }
            guard !Task.isCancelled else { return }
            (album, artist, tracks) = (found, foundArtist, loaded)
            savedQueue = await app.savedShuffledQueue(of: .album(id: id))
        }
    }

    private func header(_ album: Album) -> PlaylistHeader {
        PlaylistHeader(
            source: .album(id: id), title: album.title, subtitle: album.artist,
            showArtist: artist.map { artist in { navigation.show(artist) } },
            details: details(album), artworkIDs: album.artworkID.map { [$0] } ?? [],
            canPlay: !tracks.isEmpty)
    }

    /// "1973 · 10 tracks · 43 min"
    private func details(_ album: Album) -> String {
        // Unknown until downloaded for some tracks on demand (plan D25): left out rather than "0 min".
        let length =
            album.duration > 0
            ? Duration.seconds(album.duration).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
            : nil
        let tracks = String(localized: "\(album.trackCount) tracks")
        return [album.year.map(String.init), tracks, length].compactMap(\.self).joined(separator: " · ")
    }
}

/// A custom playlist (Phase 5): its tracks in its order, or in the order they play when shuffled (then Edit only
/// removes: its own order isn't what's shown). Tapping one plays the playlist from it; a track whose file is no longer
/// on this iPhone stays listed, and comes back with it.
struct CustomPlaylistView: View {
    let source: PlaylistSource
    private var app: AppDelegate { .shared }
    @Environment(\.dismiss) private var dismiss
    @State private var summary: PlaylistSummary?
    @State private var entries: [Entry]?
    @State private var renaming = false
    @State private var deleting = false
    @State private var savedQueue: QueueState?
    @State private var query = ""

    struct Entry: Identifiable {
        let id: TrackID
        /// Nil when its file isn't on this iPhone.
        let track: Track?
    }

    var body: some View {
        let title = summary?.name ?? ""
        let count = entries?.count ?? 0
        let queue = app.shownQueue(of: source, saved: savedQueue)
        let played = Set(queue?.played ?? [])
        let searching = !query.allSatisfy(\.isWhitespace)
        // A track not on this iPhone has nothing to match: hidden while searching.
        let found = (entries ?? []).filter { !searching || $0.track?.isFound(by: query) == true }
        let shown = queue.map { $0.inPlayOrder(found) { app.playerID($0.id) } } ?? found
        let header = PlaylistHeader(
            source: source, title: title, subtitle: nil,
            details: String(localized: "\(count) tracks"), artworkIDs: summary?.artworkIDs ?? [],
            placeholder: "music.note.list", canPlay: entries?.contains { $0.track != nil } ?? false)
        Group {
            #if os(macOS)
                VStack(spacing: 0) {
                    if !searching { header }  // searching: only the tracks found
                    TrackTable(
                        rows: shown.enumerated().map { index, entry in
                            TrackTable.Row(
                                id: entry.id, number: index + 1, track: entry.track,
                                played: played.contains(app.playerID(entry.id)))
                        },
                        source: source,
                        remove: { ids in edit { $0.removeAll { ids.contains($0.id) } } },
                        // In its own order only, as on iOS.
                        move: queue != nil || searching ? nil : { ids, before in edit { $0.move(ids, before: before) } }
                    )
                    .overlay {
                        if entries?.isEmpty == true {
                            ContentUnavailableView(
                                "No Songs", systemImage: "music.note.list",
                                description: Text("Add songs from Albums, Folders or search."))
                        }
                    }
                }
            #else
                list(shown, header: header, played: played, searching: searching, queue: queue)
            #endif
        }
        .findInPlaylist($query, noResults: searching && shown.isEmpty && entries?.isEmpty == false)
        .navigationTitle(title)
        .inlineNavigationTitle()
        .hidesTabBar()  // a playlist gets the whole screen; the mini player stays
        .toolbar {
            #if os(iOS)  // the Mac's table reorders by dragging and removes with Delete
                if entries?.isEmpty == false { ToolbarItem(placement: .trailing) { EditButton() } }
            #endif
            DefaultToolbarItem(kind: .search, placement: .trailing)  // after Edit: Find, Rules, ···
            ToolbarItemGroup(placement: .trailing) {
                RulesButton(source: source, title: title)
                Menu("More", systemImage: "ellipsis") {
                    KeepDownloadedToggle(source: source)
                    Divider()
                    Button("Rename…", systemImage: "pencil") { renaming = true }
                    Button("Delete Playlist…", systemImage: "trash", role: .destructive) { deleting = true }
                }
            }
        }
        .customPlaylistActions(source, name: title, renaming: $renaming, deleting: $deleting) { dismiss() }
        // Again when it starts or stops playing: its saved queue is what's shown then.
        .task(id: [app.libraryRevision, app.rulesRevision, app.player?.playlist?.source == source ? 1 : 0]) {
            savedQueue = await app.savedShuffledQueue(of: source)
            let ids = (await app.read("Custom playlist tracks") { try await $0.customTrackIDs(of: source) } ?? [])
                .filter(
                    app.lists)
            let tracks = await app.read("Tracks") { try await $0.tracks(ids) } ?? [:]
            let found = await app.read("Custom playlist summary") { try await $0.summary(of: source) }
            guard !Task.isCancelled else { return }
            (summary, entries) = (found, ids.map { Entry(id: $0, track: tracks[$0]) })
        }
    }

    #if os(iOS)
        private func list(
            _ shown: [Entry], header: PlaylistHeader, played: Set<TrackID>, searching: Bool, queue: QueueState?
        ) -> some View {
            List {
                if !searching { Section { header } }  // searching: only the tracks found
                Section {
                    ForEach(shown) { entry in
                        if let track = entry.track {
                            Button {
                                Task { await app.play(source, startingAt: track.blobID) }
                            } label: {
                                TrackRow(
                                    title: track.title ?? String(localized: "Untitled"), artist: track.artist,
                                    duration: track.duration,
                                    isCurrent: app.isCurrent(track.blobID),
                                    played: played.contains(app.playerID(track.blobID)),
                                    available: app.canPlay(track.blobID))
                            }
                            .tint(.primary)
                            .contextMenu {
                                PlayNextButton(source: source, track: track.blobID)
                                AddToPlaylistMenu(addition: .tracks([track.blobID]), excluding: source)
                                GoToButtons(track: track.blobID, source: source)
                            }
                        } else {
                            Text("Not on This iPhone").foregroundStyle(.secondary)
                        }
                    }
                    // In a List, so a row swipes to delete; Edit drags them to reorder, in their own order only.
                    .onMove(
                        perform: queue != nil || searching
                            ? nil : { from, to in edit { $0.move(fromOffsets: from, toOffset: to) } }
                    )
                    .onDelete { offsets in
                        let removed = Set(offsets.map { shown[$0].id })
                        edit { $0.removeAll { removed.contains($0.id) } }
                    }
                } footer: {
                    if entries?.isEmpty == true {
                        Text("Add songs from Albums, Folders or search.")
                    }
                }
            }
        }
    #endif

    /// Shows a reorder or a removal at once, then saves it; the queue follows if it's playing.
    private func edit(_ change: (inout [Entry]) -> Void) {
        guard var list = entries else { return }
        change(&list)
        entries = list
        Task { await app.setTracks(list.map(\.id), of: source) }
    }
}

extension View {
    /// Rename and Delete for a custom playlist, shown when `renaming` or `deleting` is set (from a menu). `deleted`
    /// runs once it's gone, e.g. to leave its screen.
    func customPlaylistActions(
        _ source: PlaylistSource, name: String, renaming: Binding<Bool>, deleting: Binding<Bool>,
        deleted: @escaping () -> Void = {}
    ) -> some View {
        modifier(
            CustomPlaylistActions(source: source, name: name, renaming: renaming, deleting: deleting, deleted: deleted))
    }
}

private struct CustomPlaylistActions: ViewModifier {
    let source: PlaylistSource
    let name: String
    @Binding var renaming: Bool
    @Binding var deleting: Bool
    let deleted: () -> Void
    private var app: AppDelegate { .shared }

    func body(content: Content) -> some View {
        content
            .nameAlert("Rename Playlist", button: "Rename", isPresented: $renaming, name: name) { newName in
                Task { await app.renamePlaylist(source, to: newName) }
            }
            .confirmationDialog("Delete “\(name)”?", isPresented: $deleting, titleVisibility: .visible) {
                Button("Delete Playlist", role: .destructive) {
                    Task {
                        await app.deletePlaylist(source)
                        deleted()
                    }
                }
            } message: {
                Text("Its songs stay in your library.")
            }
    }
}

/// Most Played (plan D23): the 100 tracks played most over the period picked, each period its own playlist with its
/// own rules and queue. Each row shows its rank and plays; shuffled, the list is in the order it plays. The ranking is
/// read when the screen opens: plays counted while it's open show the next time.
struct MostPlayedView: View {
    private var app: AppDelegate { .shared }
    @AppStorage(.mostPlayedPeriod) private var period = PlayPeriod.month
    @State private var ranking: [Ranked]?
    @State private var summary: PlaylistSummary?
    @State private var savedQueue: QueueState?
    @State private var query = ""

    struct Ranked: Identifiable {
        let rank: Int
        let track: Track
        let plays: Int
        var id: TrackID { track.blobID }
    }

    var body: some View {
        let source = PlaylistSource.mostPlayed(period: period)
        let queue = app.shownQueue(of: source, saved: savedQueue)
        let played = Set(queue?.played ?? [])
        let rows = ranking ?? []
        let searching = !query.allSatisfy(\.isWhitespace)
        let found = rows.filter { $0.track.isFound(by: query) }
        let shown = queue?.inPlayOrder(found, id: \.id) ?? found
        let header = PlaylistHeader(
            source: source, title: String(localized: "Most Played"), subtitle: nil,
            details: String(localized: "\(rows.count) tracks"),
            artworkIDs: summary?.artworkIDs ?? [], placeholder: "chart.bar", canPlay: !rows.isEmpty)
        let periods = Picker("Period", selection: $period) {
            Text("7 Days").tag(PlayPeriod.week)
            Text("30 Days").tag(PlayPeriod.month)
            Text("All Time").tag(PlayPeriod.allTime)
        }
        .pickerStyle(.segmented)
        Group {
            #if os(macOS)
                VStack(spacing: 0) {
                    if !searching { header }  // searching: only the tracks found, in the period picked
                    periods.labelsHidden().fixedSize().padding(.bottom, 12)
                    TrackTable(
                        rows: shown.map {
                            TrackTable.Row(
                                id: $0.id, number: $0.rank, track: $0.track, played: played.contains($0.id),
                                detail: $0.plays.formatted())
                        },
                        source: source, detailTitle: "Plays"
                    )
                    .overlay {
                        if ranking?.isEmpty == true {
                            ContentUnavailableView("Nothing played in this period.", systemImage: "chart.bar")
                        }
                    }
                }
            #else
                List {
                    Section {
                        if !searching { header }  // searching: only the tracks found, in the period picked
                        periods
                            .listRowBackground(Color.clear)
                            .listRowInsets(.init(top: 0, leading: 0, bottom: 8, trailing: 0))
                    }
                    Section {
                        ForEach(shown) { row in
                            Button {
                                Task { await app.play(source, startingAt: row.id) }
                            } label: {
                                TrackRow(
                                    number: row.rank, title: row.track.title ?? String(localized: "Untitled"),
                                    artist: [row.track.artist, String(localized: "\(row.plays) plays")]
                                        .compactMap(\.self).joined(separator: " · "),
                                    duration: row.track.duration, isCurrent: app.player?.queue?.current == row.id,
                                    played: played.contains(row.id), available: app.canPlay(row.id))
                            }
                            .tint(.primary)
                            .contextMenu {
                                PlayNextButton(source: source, track: row.id)
                                AddToPlaylistMenu(addition: .tracks([row.id]))
                                GoToButtons(track: row.id, source: source)
                            }
                        }
                    } footer: {
                        if ranking?.isEmpty == true { Text("Nothing played in this period.") }
                    }
                }
            #endif
        }
        .findInPlaylist($query, noResults: found.isEmpty && !rows.isEmpty)
        .navigationTitle("Most Played")
        .inlineNavigationTitle()
        .hidesTabBar()  // a playlist gets the whole screen; the mini player stays
        .toolbar {
            DefaultToolbarItem(kind: .search, placement: .trailing)  // Find first, then Rules, then ···
            ToolbarItemGroup(placement: .trailing) {
                RulesButton(source: source, title: String(localized: "Most Played · \(period.title)"))
                Menu("More", systemImage: "ellipsis") { AddToPlaylistMenu(addition: .playlist(source)) }
            }
        }
        .onChange(of: period) { savedQueue = nil }  // not the last period's order over this one's tracks
        // Again for another period, and when it starts or stops playing: its saved queue is what's shown then.
        .task(id: [AnyHashable(app.libraryRevision), app.rulesRevision, period, app.player?.playlist?.source == source])
        {
            let ranked = await app.read("Most Played") { try await $0.mostPlayed(period, now: .now) } ?? []
            let tracks = await app.read("Most Played tracks") { try await $0.tracks(ranked.map(\.track)) } ?? [:]
            let found = await app.read("Most Played summary") { try await $0.summary(of: source) }
            guard !Task.isCancelled else { return }
            // Ranked among every track played: Downloaded Only (plan D35) hides some, not their place.
            ranking = ranked.enumerated().compactMap { index, entry in
                tracks[entry.track].flatMap {
                    app.lists($0.blobID) ? Ranked(rank: index + 1, track: $0, plays: entry.plays) : nil
                }
            }
            summary = found
            savedQueue = await app.savedShuffledQueue(of: source)
        }
    }
}
