import Foundation
import GRDB
import SalemCore

// Keep Downloaded from the library (plan D25): a folder of a server, an album or a custom playlist kept downloaded on
// this device, besides the folders a server keeps (`Source.keptFolders`). A flag on its playlist, never shared (D31).
extension LibraryDatabase {
    /// Keeps the playlist of `source` downloaded here, or stops: its files then stay, as the cache's. Created with
    /// `rules` the first time, unstamped, as playing one is.
    public func setKept(_ kept: Bool, _ source: PlaylistSource, rules: PlaybackRules = PlaybackRules()) throws {
        guard let id = try playlist(for: source, rules: rules).id else { return }
        try writer.write { try $0.execute(sql: "UPDATE playlist SET kept = ? WHERE id = ?", arguments: [kept, id]) }
    }

    /// The playlists kept downloaded here.
    public func keptSources() async throws -> Set<PlaylistSource> {
        try await writer.read { db in
            Set(try Playlist.fetchAll(db, sql: "SELECT * FROM playlist WHERE kept").map(\.source))
        }
    }

    /// What a sync of `sourceID` keeps downloaded besides its own kept folders: the folders kept from the library, and
    /// the paths of the tracks of kept albums and custom playlists, on demand or evicted.
    ///
    /// ponytail: read before the listing, so a track new to a kept album, known by its tags only after this sync,
    /// downloads at the next one. Plan again after reading tags if that wait bites.
    public func kept(in sourceID: SourceID) async throws -> (folders: [RemotePath], paths: Set<RemotePath>) {
        try await writer.read { db in
            let folders = try String.fetchAll(
                db,
                sql: """
                    SELECT json_extract(source, '$.folder.path') FROM playlist
                    WHERE kept AND json_extract(source, '$.folder.sourceID') = ?
                    """, arguments: [sourceID])
            let paths = try String.fetchSet(
                db, sql: "SELECT path FROM syncEntry WHERE sourceID = ? AND blobID IN \(Self.keptTracks)",
                arguments: [sourceID])
            return (folders, paths)
        }
    }

    /// How many of the tracks of `source` are downloaded, and on which servers they are: what its screen shows while
    /// it's kept, and what keeping it syncs.
    public struct Downloads: Equatable, Sendable {
        public var downloaded = 0
        public var total = 0
        public var servers: Set<SourceID> = []

        public var isComplete: Bool { downloaded == total }
    }

    public func downloads(of source: PlaylistSource) async throws -> Downloads {
        guard let ids = try await trackIDs(of: source) else { return Downloads() }
        let json = String(decoding: try JSONEncoder().encode(ids), as: UTF8.self)
        return try await writer.read { db in
            let tracks = "(SELECT value FROM json_each(?))"
            return Downloads(
                downloaded: try Int.fetchOne(
                    db, sql: "SELECT COUNT(*) FROM blob WHERE stored AND id IN \(tracks)", arguments: [json]) ?? 0,
                total: Set(ids).count,
                servers: try SourceID.fetchSet(
                    db,
                    sql: """
                        SELECT DISTINCT sourceID FROM syncEntry JOIN source ON source.id = sourceID
                        WHERE source.kind NOT IN ('documents', 'opened') AND blobID IN \(tracks)
                        """, arguments: [json]))
        }
    }

    /// SQL: the tracks of the albums and custom playlists kept downloaded, in parentheses.
    static let keptTracks = """
        (SELECT track.blobID FROM track JOIN playlist
            ON playlist.kept AND json_extract(playlist.source, '$.album.id') = track.albumKey
            WHERE \(Track.formsAlbum)
         UNION SELECT playlistTrack.blobID FROM playlistTrack JOIN playlist
            ON playlist.kept AND playlist.id = playlistTrack.playlistID)
        """

    /// SQL over `syncEntry`: whether its path is under a folder kept downloaded, by its server or from the library
    /// ("" is the whole server).
    static let inKeptFolder = """
        EXISTS (SELECT 1 FROM (
                SELECT source.id AS sourceID, kept.value AS path FROM source, json_each(source.keptFolders) AS kept
                UNION ALL SELECT json_extract(source, '$.folder.sourceID'), json_extract(source, '$.folder.path')
                FROM playlist WHERE kept) AS kept
            WHERE kept.sourceID = syncEntry.sourceID AND (kept.path = '' OR syncEntry.path = kept.path
                OR substr(syncEntry.path, 1, length(kept.path) + 1) = kept.path || '/'))
        """
}
