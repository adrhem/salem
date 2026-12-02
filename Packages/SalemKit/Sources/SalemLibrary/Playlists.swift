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
    /// The album's cover, or the first one found in the folder by path.
    public var artworkID: String?
    public var id: PlaylistSource { source }

    public init(source: PlaylistSource, title: String, subtitle: String? = nil, artworkID: String? = nil) {
        self.source = source
        self.title = title
        self.subtitle = subtitle
        self.artworkID = artworkID
    }

    /// An album as a playlist.
    public init(_ album: Album) {
        self.init(source: .album(id: album.id), title: album.title, subtitle: album.artist, artworkID: album.artworkID)
    }
}

extension LibraryDatabase {
    /// What a playlist of `source` plays now, in natural order: after a rescan, its queue is reconciled with this.
    /// Nil for a custom playlist (Phase 5).
    public func trackIDs(of source: PlaylistSource, includeSubfolders: Bool = true) async throws -> [TrackID]? {
        switch source {
        case .folder(let sourceID, let path):
            try await contents(of: Folder(sourceID: sourceID, path: path)).trackIDs(
                includeSubfolders: includeSubfolders)
        case .album(let id): try await tracks(of: id).map(\.blobID)
        case .custom: nil
        }
    }

    /// The playlists played, the latest first, leaving out those whose folder or album is gone.
    public func recentlyPlayed() async throws -> [PlaylistSummary] {
        try await writer.read { db in
            try Playlist.fetchAll(
                db,
                sql: """
                    SELECT playlist.* FROM playlist JOIN playlistState ON playlistState.playlistID = playlist.id
                    ORDER BY playlistState.playedAt DESC
                    """
            ).compactMap { try Self.summary(of: $0.source, db) }
        }
    }

    /// The playlists on the Playlists shelf (plan D20), the latest played first, then those never played; those whose
    /// folder or album is gone are left out.
    public func listedPlaylists() async throws -> [PlaylistSummary] {
        try await writer.read { db in
            try Playlist.fetchAll(
                db,
                sql: """
                    SELECT playlist.* FROM playlist LEFT JOIN playlistState ON playlistState.playlistID = playlist.id
                    WHERE playlist.listed ORDER BY playlistState.playedAt DESC NULLS LAST, playlist.id DESC
                    """
            ).compactMap { try Self.summary(of: $0.source, db) }
        }
    }

    /// The sources of the playlists on the Playlists shelf, gone or not: what menus offer to add or remove.
    public func listedSources() async throws -> Set<PlaylistSource> {
        try await writer.read { db in
            Set(try Playlist.fetchAll(db, sql: "SELECT * FROM playlist WHERE listed").map(\.source))
        }
    }

    /// How lists show `source`; nil when its folder or album is gone.
    public func summary(of source: PlaylistSource) async throws -> PlaylistSummary? {
        try await writer.read { try Self.summary(of: source, $0) }
    }

    /// The folder a track is in (the first, by source and path, when it's in several); nil if it's in none.
    public func folder(of track: TrackID) async throws -> Folder? {
        try await writer.read { db in
            try Row.fetchOne(
                db, sql: "SELECT sourceID, path FROM syncEntry WHERE blobID = ? ORDER BY sourceID, path LIMIT 1",
                arguments: [track]
            ).map { row in
                let path: String = row["path"]
                return Folder(
                    sourceID: row["sourceID"], path: path.lastIndex(of: "/").map { String(path[..<$0]) } ?? "")
            }
        }
    }

    /// The album `id`, nil when no track has it anymore.
    public func album(_ id: AlbumID) async throws -> Album? {
        try await writer.read { try Album.fetchOne($0, sql: Album.sql(where: "albumKey = ?"), arguments: [id]) }
    }

    private static func summary(of source: PlaylistSource, _ db: Database) throws -> PlaylistSummary? {
        switch source {
        case .folder(let sourceID, let path):
            // Two lookups that stop at the first row in path order, both on the (sourceID, path) index.
            let (low, high) = pathRange(under: path)
            let range = "sourceID = ? AND path >= ? AND path < ?"
            guard
                try Bool.fetchOne(
                    db, sql: "SELECT EXISTS (SELECT 1 FROM syncEntry WHERE \(range))",
                    arguments: [sourceID, low, high]) == true
            else { return nil }
            let artworkID = try String.fetchOne(
                db,
                sql: """
                    SELECT track.artworkID FROM syncEntry JOIN track ON track.blobID = syncEntry.blobID
                    WHERE \(range) AND track.artworkID IS NOT NULL ORDER BY path LIMIT 1
                    """, arguments: [sourceID, low, high])
            let components = path.split(separator: "/")
            // A source's top folder is called by the source's name.
            let title =
                try components.last.map(String.init)
                ?? String.fetchOne(db, sql: "SELECT name FROM source WHERE id = ?", arguments: [sourceID]) ?? ""
            return PlaylistSummary(
                source: source, title: title, subtitle: components.dropLast().last.map(String.init),
                artworkID: artworkID)
        case .album(let id):
            guard let album = try Album.fetchOne(db, sql: Album.sql(where: "albumKey = ?"), arguments: [id]) else {
                return nil
            }
            return PlaylistSummary(album)
        case .custom:
            return nil
        }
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
    private static func key(of source: PlaylistSource) throws -> String {
        String(decoding: try Playlist.databaseJSONEncoder(for: "source").encode(source), as: UTF8.self)
    }

    /// Adds the playlist of `source` to the Playlists shelf, or takes it off (plan D20); created with `rules` the first
    /// time. Only the shelf changes: its rules and queue stay. `listed` isn't a `Playlist` property on purpose, so a
    /// copy held while it plays can't write it back stale.
    public func setListed(_ listed: Bool, _ source: PlaylistSource, rules: PlaybackRules = PlaybackRules()) throws {
        guard let id = try playlist(for: source, rules: rules).id else { return }
        try writer.write {
            try $0.execute(sql: "UPDATE playlist SET listed = ? WHERE id = ?", arguments: [listed, id])
        }
    }

    public func update(_ playlist: Playlist) throws {
        try writer.write { try playlist.update($0) }
    }

    public func savedQueue(of playlistID: Int64) throws -> QueueState? {
        try writer.read { try PlaylistState.fetchOne($0, key: playlistID)?.queue }
    }

    /// Whether the playlist has a saved queue, without decoding it (a 20,000-track queue is ~1.4 MB of JSON).
    public func hasSavedQueue(_ playlistID: Int64) throws -> Bool {
        try writer.read { try PlaylistState.exists($0, key: playlistID) }
    }

    public func save(_ queue: QueueState, of playlistID: Int64, at date: Date) throws {
        try writer.write { try PlaylistState(playlistID: playlistID, queue: queue, playedAt: date).save($0) }
    }

    /// Updates only the second inside the current track of a saved queue: what the periodic save writes.
    public func saveElapsed(_ elapsed: TimeInterval, of playlistID: Int64, at date: Date) throws {
        try writer.write { db in
            try db.execute(
                sql:
                    "UPDATE playlistState SET queue = json_set(queue, '$.elapsed', ?), playedAt = ? WHERE playlistID = ?",
                arguments: [elapsed, date.timeIntervalSinceReferenceDate, playlistID])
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
}
