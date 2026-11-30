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

extension LibraryDatabase {
    /// What a playlist of `source` plays now, in natural order: after a rescan, its queue is reconciled with this.
    /// Nil for a custom playlist (Phase 5).
    public func trackIDs(of source: PlaylistSource) async throws -> [TrackID]? {
        switch source {
        case .folder(let path): try await contents(of: path).playlist
        case .album(let id): try await tracks(of: id).map(\.blobID)
        case .custom: nil
        }
    }
}

// The few reads and writes playback needs, synchronous: each touches one row, and the player calls them on the main
// thread at track changes and every few seconds.
extension LibraryDatabase {
    /// The playlist for `source`, created with `rules` the first time.
    public func playlist(for source: PlaylistSource, rules: PlaybackRules = PlaybackRules()) throws -> Playlist {
        // The same JSON GRDB writes for the column (sorted keys), so the lookup matches it exactly.
        let key = String(decoding: try Playlist.databaseJSONEncoder(for: "source").encode(source), as: UTF8.self)
        return try writer.write { db in
            if let playlist = try Playlist.filter(Column("source") == key).fetchOne(db) {
                return playlist
            }
            var playlist = Playlist(source: source, rules: rules)
            try playlist.insert(db)
            return playlist
        }
    }

    public func update(_ playlist: Playlist) throws {
        try writer.write { try playlist.update($0) }
    }

    public func savedQueue(of playlistID: Int64) throws -> QueueState? {
        try writer.read { try PlaylistState.fetchOne($0, key: playlistID)?.queue }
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
