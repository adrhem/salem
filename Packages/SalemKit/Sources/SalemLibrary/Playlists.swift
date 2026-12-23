import Foundation
import GRDB
import SalemCore

/// A playlist and its rules (plan D10). Created the first time its source is played.
public struct Playlist: Codable, Identifiable, Equatable, Sendable, FetchableRecord, MutablePersistableRecord {
    /// Nil until inserted.
    public var id: Int64?
    /// Stored as JSON; unique, so each folder or album has one playlist.
    public var source: PlaylistSource
    public var rules: PlaybackRules

    public init(id: Int64? = nil, source: PlaylistSource, rules: PlaybackRules) {
        self.id = id
        self.source = source
        self.rules = rules
    }

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }
}

/// Where a playlist was left: its queue, with the second inside the current track. One per playlist.
public struct PlaylistState: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    public var playlistID: Int64
    public var queue: QueueState
    /// When it was last saved while being played: the latest one is what the app restores on launch.
    public var playedAt: Date

    public init(playlistID: Int64, queue: QueueState, playedAt: Date) {
        self.playlistID = playlistID
        self.queue = queue
        self.playedAt = playedAt
    }

    public static func databaseDateEncodingStrategy(for column: String) -> DatabaseDateEncodingStrategy {
        .timeIntervalSinceReferenceDate
    }

    public static func databaseDateDecodingStrategy(for column: String) -> DatabaseDateDecodingStrategy {
        .timeIntervalSinceReferenceDate
    }
}

/// A playlist as lists show it: its name, a second line and a cover.
public struct PlaylistSummary: Identifiable, Hashable, Sendable {
    public var source: PlaylistSource
    /// The folder's name, or the album's title.
    public var title: String
    /// The folder it's in, or the album's artist.
    public var subtitle: String?
    /// The album's cover; for a folder or a custom playlist, its first four different covers, in path or playlist
    /// order: four make a 2×2 cover.
    public var artworkIDs: [String]
    public var id: PlaylistSource { source }

    /// The first cover, the one shown alone.
    public var artworkID: String? { artworkIDs.first }

    public init(source: PlaylistSource, title: String, subtitle: String? = nil, artworkIDs: [String] = []) {
        self.source = source
        self.title = title
        self.subtitle = subtitle
        self.artworkIDs = artworkIDs
    }

    /// An album as a playlist.
    public init(_ album: Album) {
        self.init(
            source: .album(id: album.id), title: album.title, subtitle: album.artist,
            artworkIDs: album.artworkID.map { [$0] } ?? [])
    }
}

extension LibraryDatabase {
    /// What a playlist of `source` plays now, in natural order: after a rescan, its queue is reconciled with this.
    /// A custom playlist's tracks that are on this device, in its order; nil if it was deleted.
    public func trackIDs(of source: PlaylistSource, includeSubfolders: Bool = true) async throws -> [TrackID]? {
        switch source {
        case .folder(let sourceID, let path):
            try await contents(of: Folder(sourceID: sourceID, path: path)).trackIDs(
                includeSubfolders: includeSubfolders)
        case .album(let id): try await tracks(of: id).map(\.blobID)
        case .custom: try await customTrackIDs(of: source, availableOnly: true)
        case .mostPlayed(let period): try await mostPlayed(period, now: .now).map(\.track)
        }
    }

    /// The playlists played, the latest first, at most `limit`, leaving out those whose folder or album is gone; with
    /// `downloadedOnly`, also those with nothing on this device (plan D35).
    public func recentlyPlayed(limit: Int = .max, downloadedOnly: Bool = false) async throws -> [PlaylistSummary] {
        try await writer.read { db in
            let playlists = try Playlist.fetchCursor(
                db,
                sql: """
                    SELECT playlist.* FROM playlist JOIN playlistState ON playlistState.playlistID = playlist.id
                    ORDER BY playlistState.playedAt DESC
                    """)
            let opened = try Self.openedSourceIDs(db)
            var summaries: [PlaylistSummary] = []
            while summaries.count < limit, let playlist = try playlists.next() {
                if !Self.isOpened(playlist.source, opened),
                    let summary = try Self.summary(of: playlist.source, downloadedOnly: downloadedOnly, db)
                {
                    summaries.append(summary)
                }
            }
            return summaries
        }
    }

    /// The playlists on the Playlists shelf (plan D20), the latest played first, then those never played; those whose
    /// folder or album is gone are left out; with `downloadedOnly`, also folders with nothing on this device (plan D35).
    public func listedPlaylists(downloadedOnly: Bool = false) async throws -> [PlaylistSummary] {
        try await writer.read { db in
            let opened = try Self.openedSourceIDs(db)
            return try Playlist.fetchAll(
                db,
                sql: """
                    SELECT playlist.* FROM playlist LEFT JOIN playlistState ON playlistState.playlistID = playlist.id
                    WHERE playlist.listed ORDER BY playlistState.playedAt DESC NULLS LAST, playlist.id DESC
                    """
            ).compactMap {
                Self.isOpened($0.source, opened)
                    ? nil : try Self.summary(of: $0.source, downloadedOnly: downloadedOnly, db)
            }
        }
    }

    static func openedSourceIDs(_ db: Database) throws -> Set<SourceID> {
        Set(try SourceID.fetchAll(db, sql: "SELECT id FROM source WHERE kind = 'opened'"))
    }

    /// Whether `source` is the playlist of files opened only to play (plan D33): left out of every list.
    static func isOpened(_ source: PlaylistSource, _ opened: Set<SourceID>) -> Bool {
        if case .folder(let sourceID, _) = source { opened.contains(sourceID) } else { false }
    }

    /// The sources of the playlists on the Playlists shelf, gone or not: what menus offer to add or remove.
    public func listedSources() async throws -> Set<PlaylistSource> {
        try await writer.read { db in
            Set(try Playlist.fetchAll(db, sql: "SELECT * FROM playlist WHERE listed").map(\.source))
        }
    }

    /// How lists show `source`; nil when its folder or album is gone, or with `downloadedOnly` has nothing on this
    /// device (plan D35; a custom playlist is always there).
    public func summary(of source: PlaylistSource, downloadedOnly: Bool = false) async throws -> PlaylistSummary? {
        try await writer.read { try Self.summary(of: source, downloadedOnly: downloadedOnly, $0) }
    }

    /// The folder a track is in (the first, by source and path, when it's in several); nil if it's in none.
    public func folder(of track: TrackID) async throws -> Folder? {
        try await writer.read { db in
            try Row.fetchOne(
                db,
                sql: """
                    SELECT sourceID, path FROM syncEntry WHERE blobID = ? AND sourceID NOT IN \(Source.openedIDs)
                    ORDER BY sourceID, path LIMIT 1
                    """,
                arguments: [track]
            ).map { row in
                let path: String = row["path"]
                return Folder(
                    sourceID: row["sourceID"], path: path.lastIndex(of: "/").map { String(path[..<$0]) } ?? "")
            }
        }
    }

    /// Where a track's file came from: its source's name and its path there; the first copy when there are several.
    public func location(of track: TrackID) async throws -> (source: String, path: String)? {
        try await writer.read { db in
            try Row.fetchOne(
                db,
                sql: """
                    SELECT source.name, syncEntry.path FROM syncEntry JOIN source ON source.id = syncEntry.sourceID
                    WHERE blobID = ? AND source.kind != 'opened' ORDER BY sourceID, path LIMIT 1
                    """, arguments: [track]
            ).map { (source: $0["name"], path: $0["path"]) }
        }
    }

    /// The album `id`, nil when no track has it anymore; with `downloadedOnly`, its tracks on this device (plan D35).
    public func album(_ id: AlbumID, downloadedOnly: Bool = false) async throws -> Album? {
        try await writer.read {
            try Album.fetchOne(
                $0, sql: Album.sql(where: "albumKey = ? AND \(Track.downloaded(downloadedOnly))"), arguments: [id])
        }
    }

    private static func summary(of source: PlaylistSource, downloadedOnly: Bool, _ db: Database) throws
        -> PlaylistSummary?
    {
        switch source {
        case .folder(let sourceID, let path):
            // Two lookups that stop at the first row in path order, both on the (sourceID, path) index.
            let (low, high) = pathRange(under: path)
            let range = "sourceID = ? AND path >= ? AND path < ?"
            guard
                try Bool.fetchOne(
                    db,
                    sql: """
                        SELECT EXISTS (SELECT 1 FROM syncEntry WHERE \(range)
                          AND \(Track.downloaded(downloadedOnly, in: "syncEntry")))
                        """,
                    arguments: [sourceID, low, high]) == true
            else { return nil }
            let artworkIDs =
                try shuffledCovers(of: source, db)
                ?? firstCovers(
                    db,
                    sql: """
                        SELECT track.artworkID FROM syncEntry JOIN track ON track.blobID = syncEntry.blobID
                        WHERE \(range) AND track.artworkID IS NOT NULL ORDER BY path
                        """, arguments: [sourceID, low, high])
            let components = path.split(separator: "/")
            // A source's top folder is called by the source's name.
            let title =
                try components.last.map(String.init)
                ?? String.fetchOne(db, sql: "SELECT name FROM source WHERE id = ?", arguments: [sourceID]) ?? ""
            return PlaylistSummary(
                source: source, title: title, subtitle: components.dropLast().last.map(String.init),
                artworkIDs: artworkIDs)
        case .album(let id):
            guard
                let album = try Album.fetchOne(
                    db, sql: Album.sql(where: "albumKey = ? AND \(Track.downloaded(downloadedOnly))"), arguments: [id])
            else { return nil }
            return PlaylistSummary(album)
        case .custom:
            guard
                let name = try String.fetchOne(
                    db, sql: "SELECT name FROM playlist WHERE source = ?", arguments: [key(of: source)])
            else { return nil }
            let artworkIDs =
                try shuffledCovers(of: source, db)
                ?? firstCovers(
                    db,
                    sql: """
                        SELECT track.artworkID FROM playlistTrack JOIN track ON track.blobID = playlistTrack.blobID
                        WHERE playlistID = (SELECT id FROM playlist WHERE source = ?) AND track.artworkID IS NOT NULL
                        ORDER BY position
                        """, arguments: [key(of: source)])
            return PlaylistSummary(source: source, title: name, artworkIDs: artworkIDs)
        case .mostPlayed(let period):
            // There as soon as anything was played, even with nothing in this period yet.
            guard try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM everyTrackPlay)") == true else { return nil }
            let artworkIDs =
                try shuffledCovers(of: source, db)
                ?? covers(of: mostPlayed(period, now: .now, limit: 100, db).map(\.track), db)
            return PlaylistSummary(source: source, title: "", artworkIDs: artworkIDs)  // named by the app (plan D28)
        }
    }

    /// The first four different covers in the order a shuffled playlist's cycle plays, so its 2×2 cover changes with
    /// each shuffle; nil when it isn't shuffled or has no saved queue (then its covers go by its own order). Reads the
    /// cached `artworkIDs` column (migration v11) without decoding the full queue JSON; falls back to decoding once for
    /// states saved before v11.
    private static func shuffledCovers(of source: PlaylistSource, _ db: Database) throws -> [String]? {
        guard let playlist = try Playlist.filter(Column("source") == key(of: source)).fetchOne(db),
            playlist.rules.shuffle, let id = playlist.id
        else { return nil }
        if let encoded = try String.fetchOne(
            db, sql: "SELECT artworkIDs FROM playlistState WHERE playlistID = ?", arguments: [id])
        {
            let found = try JSONDecoder().decode([String].self, from: Data(encoded.utf8))
            return found.isEmpty ? nil : found
        }
        guard let queue = try PlaylistState.fetchOne(db, key: id)?.queue else { return nil }
        let found = try covers(of: cycleTracks(of: queue), db)
        return found.isEmpty ? nil : found
    }

    /// The first 200 track IDs of `queue`'s cycle, in play order: enough to find four distinct covers.
    private static func cycleTracks(of queue: QueueState) -> [TrackID] {
        queue.order.prefix(200).compactMap {
            queue.trackIDs.indices.contains($0) ? queue.trackIDs[$0] : nil
        }
    }

    /// Stores the first four distinct covers of `queue`'s cycle on `playlistState` (migration v11).
    static func saveArtworkIDs(of queue: QueueState, for playlistID: Int64, _ db: Database) throws {
        let artworkIDs = try covers(of: cycleTracks(of: queue), db)
        let json = String(decoding: try JSONEncoder().encode(artworkIDs), as: UTF8.self)
        try db.execute(
            sql: "UPDATE playlistState SET artworkIDs = ? WHERE playlistID = ?", arguments: [json, playlistID])
    }

    /// Finds again the cached covers (`saveArtworkIDs`) of the queues with one that isn't in `artworkIDs`, those tracks
    /// have now. Only those queues are decoded.
    static func refreshArtworkIDs(notIn artworkIDs: Set<String>, _ db: Database) throws {
        let cached = try Row.fetchAll(
            db, sql: "SELECT playlistID, artworkIDs FROM playlistState WHERE artworkIDs IS NOT NULL")
        for row in cached {
            let covers = try JSONDecoder().decode([String].self, from: Data((row["artworkIDs"] as String).utf8))
            let id: Int64 = row["playlistID"]
            guard !artworkIDs.isSuperset(of: covers), let state = try PlaylistState.fetchOne(db, key: id) else {
                continue
            }
            try saveArtworkIDs(of: state.queue, for: id, db)
        }
    }

    /// Finds again the cached covers (`saveArtworkIDs`) of the queues that contain `track`: when a provisional track's
    /// cover changes under the same ID (`LibraryScanner.addTags`), even if another track still uses the old cover or
    /// it had none before.
    static func refreshArtworkIDs(holding track: TrackID, _ db: Database) throws {
        let states = try PlaylistState.fetchAll(
            db,
            sql: """
                SELECT * FROM playlistState
                WHERE artworkIDs IS NOT NULL
                  AND EXISTS (SELECT 1 FROM json_each(queue, '$.trackIDs') WHERE value = ?)
                """,
            arguments: [track])
        for state in states {
            try saveArtworkIDs(of: state.queue, for: state.playlistID, db)
        }
    }

    /// The first four different covers of `tracks`, in their order. One read for all of them.
    private static func covers(of tracks: [TrackID], _ db: Database) throws -> [String] {
        let rows = try Row.fetchAll(
            db,
            sql:
                "SELECT blobID, artworkID FROM track WHERE artworkID IS NOT NULL AND blobID IN (SELECT value FROM json_each(?))",
            arguments: [String(decoding: try JSONEncoder().encode(tracks), as: UTF8.self)])
        let cover = Dictionary(
            rows.map { ($0[0] as TrackID, $0[1] as String) }, uniquingKeysWith: { first, _ in first })
        var covers: [String] = []
        for id in tracks where covers.count < 4 {
            if let artwork = cover[id], !covers.contains(artwork) { covers.append(artwork) }
        }
        return covers
    }

    /// The first four different covers that `sql` lists, in its order. It stops reading at the fourth, so the top of
    /// a 20,000-track source costs a few rows; one with fewer than four different covers is read to the end.
    private static func firstCovers(_ db: Database, sql: String, arguments: StatementArguments) throws -> [String] {
        var covers: [String] = []
        let rows = try String.fetchCursor(db, sql: sql, arguments: arguments)
        while covers.count < 4, let cover = try rows.next() {
            if !covers.contains(cover) { covers.append(cover) }
        }
        return covers
    }
}

// The few reads and writes playback needs, synchronous: each touches one row, and the player calls them on the main
// thread at track changes and every few seconds.
extension LibraryDatabase {
    /// The playlist for `source`, created with `rules` the first time (the app's defaults, plan D15).
    public func playlist(for source: PlaylistSource, rules: PlaybackRules = PlaybackRules()) throws -> Playlist {
        let key = try Self.key(of: source)
        return try writer.write { db in
            if let playlist = try Playlist.filter(Column("source") == key).fetchOne(db) {
                return playlist
            }
            var playlist = Playlist(source: source, rules: rules)
            try playlist.insert(db)
            return playlist
        }
    }

    /// The playlist for `source` if it was ever played or its rules edited; nil otherwise. Unlike
    /// `playlist(for:rules:)`, it never creates one: for screens that only show it.
    public func savedPlaylist(for source: PlaylistSource) throws -> Playlist? {
        let key = try Self.key(of: source)
        return try writer.read { try Playlist.filter(Column("source") == key).fetchOne($0) }
    }

    /// The `source` column's value: the same JSON GRDB writes for it (sorted keys), so a lookup matches it exactly.
    static func key(of source: PlaylistSource) throws -> String {
        String(decoding: try Playlist.databaseJSONEncoder(for: "source").encode(source), as: UTF8.self)
    }

    /// Adds the playlist of `source` to the Playlists shelf, or takes it off (plan D20); created with `rules` the first
    /// time. Only the shelf changes: its rules and queue stay. `listed` isn't a `Playlist` property on purpose, so a
    /// copy held while it plays can't write it back stale.
    public func setListed(_ listed: Bool, _ source: PlaylistSource, rules: PlaybackRules = PlaybackRules()) throws {
        guard let id = try playlist(for: source, rules: rules).id else { return }
        try writer.write { db in
            try db.execute(
                sql: "UPDATE playlist SET listed = ? WHERE id = ? AND listed != ?", arguments: [listed, id, listed])
            if db.changesCount > 0 { try Self.stamp("playlist", where: "id = ?", [id], db) }
        }
    }

    /// Saves a playlist's rules, stamped when they changed (plan D31).
    public func update(_ playlist: Playlist) throws {
        try writer.write { db in
            let before = try Playlist.fetchOne(db, id: playlist.id)
            // Never stamped: created with these rules a moment ago, by the edit itself (`PlaybackController.setRules`).
            let unstamped =
                try Bool.fetchOne(
                    db, sql: "SELECT changedAt IS NULL FROM playlist WHERE id = ?", arguments: [playlist.id]) ?? false
            try playlist.update(db)
            if before?.rules != playlist.rules || unstamped {
                try Self.stamp("playlist", where: "id = ?", [playlist.id], db)
            }
        }
    }

    public func savedQueue(of playlistID: Int64) throws -> QueueState? {
        try writer.read { try PlaylistState.fetchOne($0, key: playlistID)?.queue }
    }

    /// The saved queue of `source` if it's shuffled and comes back as it was (`onReturn` resume): the order its screen
    /// lists. With a new cycle on return, the order shown wouldn't be the one played. Read off the main thread: a
    /// 20,000-track queue is ~1.4 MB of JSON.
    public func savedShuffledQueue(of source: PlaylistSource) async throws -> QueueState? {
        let key = try Self.key(of: source)
        return try await writer.read { db in
            guard let playlist = try Playlist.filter(Column("source") == key).fetchOne(db), playlist.rules.shuffle,
                playlist.rules.onReturn == .resume, let id = playlist.id
            else { return nil }
            return try PlaylistState.fetchOne(db, key: id)?.queue
        }
    }

    /// Whether the playlist has a saved queue, without decoding it (a 20,000-track queue is ~1.4 MB of JSON).
    public func hasSavedQueue(_ playlistID: Int64) throws -> Bool {
        try writer.read { try PlaylistState.exists($0, key: playlistID) }
    }

    /// Saves a playlist's queue, played at `date`; nil keeps when it was last played (a restore, a rescan): other
    /// devices take the queue played latest (plan D31).
    public func save(_ queue: QueueState, of playlistID: Int64, at date: Date?) throws {
        try writer.write { db in
            let playedAt =
                try date
                ?? Double.fetchOne(
                    db, sql: "SELECT playedAt FROM playlistState WHERE playlistID = ?", arguments: [playlistID]
                ).map(Date.init(timeIntervalSinceReferenceDate:)) ?? .now
            try PlaylistState(playlistID: playlistID, queue: queue, playedAt: playedAt).save(db)
            try Self.saveArtworkIDs(of: queue, for: playlistID, db)
        }
    }

    /// Updates only the second inside the current track of a saved queue: what the periodic save writes. It played at
    /// `date` only if the second moved: a save while paused leaves when it was last played; so does nil.
    public func saveElapsed(_ elapsed: TimeInterval, of playlistID: Int64, at date: Date?) throws {
        try writer.write { db in
            try db.execute(
                sql: """
                    UPDATE playlistState SET queue = json_set(queue, '$.elapsed', ?),
                        playedAt = CASE WHEN ? IS NULL OR ABS(json_extract(queue, '$.elapsed') - ?) < 0.5
                            THEN playedAt ELSE ? END
                    WHERE playlistID = ?
                    """,
                arguments: [
                    elapsed, date?.timeIntervalSinceReferenceDate, elapsed, date?.timeIntervalSinceReferenceDate,
                    playlistID,
                ])
        }
    }

    /// The playlist played last and its saved queue: what playback restores on launch.
    public func lastPlayed() throws -> (playlist: Playlist, queue: QueueState)? {
        try writer.read { db in
            guard let state = try PlaylistState.order(Column("playedAt").desc).fetchOne(db),
                let playlist = try Playlist.fetchOne(db, id: state.playlistID)
            else { return nil }
            return (playlist, state.queue)
        }
    }

    public func blob(_ id: TrackID) throws -> Blob? {
        try writer.read { try Blob.fetchOne($0, id: id) }
    }

    public func track(_ id: TrackID) throws -> Track? {
        try writer.read { try Track.fetchOne($0, key: id) }
    }

    /// The track at `path` of a source now: its SHA-256 once downloaded, its provisional ID before (plan D25); nil if
    /// the path left the library.
    public func trackID(sourceID: SourceID, path: String) throws -> TrackID? {
        try writer.read {
            try String.fetchOne(
                $0, sql: "SELECT blobID FROM syncEntry WHERE sourceID = ? AND path = ?", arguments: [sourceID, path])
        }
    }

    /// What `provisional` is called now: its SHA-256 if its path was downloaded since (plan D25), else itself.
    public func currentID(of provisional: TrackID) throws -> TrackID? {
        guard let (sourceID, path) = Blob.location(ofProvisional: provisional) else { return nil }
        return try trackID(sourceID: sourceID, path: path)
    }

    /// The tracks only on their server (plan D25): those a view dims when they can't be downloaded.
    public func notDownloaded() async throws -> Set<TrackID> {
        try await writer.read { Set(try String.fetchAll($0, sql: "SELECT id FROM blob WHERE NOT stored")) }
    }

    /// Synchronous variant of `notDownloaded()` for playback queue scanning when skipping tracks out of reach.
    public func notDownloadedIDs() throws -> Set<TrackID> {
        try writer.read { Set(try String.fetchAll($0, sql: "SELECT id FROM blob WHERE NOT stored")) }
    }

    /// Where a track not on this device can be downloaded from: a path of a server that holds it (plan D25).
    public func serverEntry(of track: TrackID) throws -> SyncEntry? {
        try writer.read {
            try SyncEntry.fetchOne(
                $0,
                sql: """
                    SELECT syncEntry.* FROM syncEntry JOIN source ON source.id = syncEntry.sourceID
                    WHERE syncEntry.blobID = ? AND source.kind NOT IN ('documents', 'opened') LIMIT 1
                    """,
                arguments: [track])
        }
    }
}

// Custom playlists (Phase 5): made by hand, on the Playlists shelf from the start (plan D20). A track is added once; an
// album or folder added is a copy of its tracks at that moment, not a link.
extension LibraryDatabase {
    /// A new empty custom playlist named `name`, with `rules` (the app's defaults, plan D15), on the Playlists shelf.
    public func createPlaylist(named name: String, rules: PlaybackRules = PlaybackRules()) throws -> Playlist {
        try writer.write { db in
            var playlist = Playlist(source: .custom(id: UUID()), rules: rules)
            try playlist.insert(db)
            try db.execute(
                sql: "UPDATE playlist SET name = ?, listed = 1 WHERE id = ?", arguments: [name, playlist.id])
            try Self.stamp("playlist", where: "id = ?", [playlist.id], db)
            return playlist
        }
    }

    public func renamePlaylist(_ source: PlaylistSource, to name: String) throws {
        try writer.write { db in
            try db.execute(
                sql: "UPDATE playlist SET name = ? WHERE source = ?", arguments: [name, Self.key(of: source)])
            try Self.stamp("playlist", where: "source = ?", [Self.key(of: source)], db)
        }
    }

    /// Deletes a playlist with its tracks list, rules and queue. The tracks themselves stay in the library.
    public func deletePlaylist(_ source: PlaylistSource) throws {
        try writer.write { db in
            try db.execute(sql: "DELETE FROM playlist WHERE source = ?", arguments: [Self.key(of: source)])
            if db.changesCount > 0, let key = try Self.sharedKey(of: source, db) { try Self.bury("playlist", key, db) }
        }
    }

    /// Adds `trackIDs` at the end of a custom playlist, leaving out those already in it. Returns how many were added.
    @discardableResult
    public func add(_ trackIDs: [TrackID], to source: PlaylistSource) throws -> Int {
        try writer.write { db in
            guard let id = try Self.customID(of: source, db) else { return 0 }
            let end =
                try Int.fetchOne(
                    db, sql: "SELECT COALESCE(MAX(position) + 1, 0) FROM playlistTrack WHERE playlistID = ?",
                    arguments: [id]) ?? 0
            var added = 0
            for trackID in trackIDs {
                try db.execute(
                    sql: "INSERT OR IGNORE INTO playlistTrack (playlistID, position, blobID) VALUES (?, ?, ?)",
                    arguments: [id, end + added, trackID])
                added += db.changesCount  // 0 when it was already there
            }
            if added > 0 { try Self.stamp("playlist", where: "id = ?", [id], db) }
            return added
        }
    }

    /// Replaces a custom playlist's tracks with `trackIDs`, in that order: after a reorder or a removal. A track given
    /// twice is kept once, where it first appears.
    public func setTracks(_ trackIDs: [TrackID], of source: PlaylistSource) throws {
        try writer.write { db in
            guard let id = try Self.customID(of: source, db) else { return }
            try db.execute(sql: "DELETE FROM playlistTrack WHERE playlistID = ?", arguments: [id])
            var seen = Set<TrackID>()
            for trackID in trackIDs where seen.insert(trackID).inserted {
                try db.execute(
                    sql: "INSERT INTO playlistTrack (playlistID, position, blobID) VALUES (?, ?, ?)",
                    arguments: [id, seen.count - 1, trackID])
            }
            try Self.stamp("playlist", where: "id = ?", [id], db)
        }
    }

    /// A custom playlist's tracks in its order, including those not on this device unless `availableOnly`; nil if it
    /// was deleted.
    public func customTrackIDs(of source: PlaylistSource, availableOnly: Bool = false) async throws -> [TrackID]? {
        try await writer.read { db in
            guard let id = try Self.customID(of: source, db) else { return nil }
            let available =
                availableOnly ? "AND EXISTS (SELECT 1 FROM track WHERE track.blobID = playlistTrack.blobID)" : ""
            return try TrackID.fetchAll(
                db, sql: "SELECT blobID FROM playlistTrack WHERE playlistID = ? \(available) ORDER BY position",
                arguments: [id])
        }
    }

    /// The tracks of `ids` that are in the library, by ID: one read for a whole playlist.
    public func tracks(_ ids: [TrackID]) async throws -> [TrackID: Track] {
        try await writer.read { db in
            Dictionary(
                try Track.fetchAll(db, keys: ids).map { ($0.blobID, $0) }, uniquingKeysWith: { first, _ in first })
        }
    }

    /// The playlist row of a custom playlist; nil if it's gone (or `source` isn't custom).
    private static func customID(of source: PlaylistSource, _ db: Database) throws -> Int64? {
        guard case .custom = source else { return nil }
        return try Int64.fetchOne(db, sql: "SELECT id FROM playlist WHERE source = ?", arguments: [key(of: source)])
    }
}
