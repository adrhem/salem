import Foundation
import GRDB
import SalemCore

/// The cache of tracks played on demand (plan D25): stored tracks that no folder kept downloaded and no Documents file
/// holds. It's kept under a size the user sets by evicting tracks, which keep their row, tags and plays.
extension LibraryScanner {
    public struct CachedTrack: Equatable, Sendable {
        public var id: TrackID
        public var size: Int64
        /// When it was last listened to (D17); nil if never: skipped, or downloaded ahead.
        public var lastPlayedAt: Date?
        public var downloadedAt: Date

        public init(id: TrackID, size: Int64, lastPlayedAt: Date?, downloadedAt: Date) {
            (self.id, self.size, self.lastPlayedAt, self.downloadedAt) = (id, size, lastPlayedAt, downloadedAt)
        }
    }

    /// The tracks in the cache. A blob is out of it when any of its paths is kept: in Documents, or in a folder kept
    /// downloaded (or inside one; "" is the whole server).
    public func cachedTracks() async throws -> [CachedTrack] {
        let rows = try await database.writer.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT blob.id, blob.size, blob.fileExtension, trackPlay.lastPlayedAt FROM blob
                    LEFT JOIN trackPlay ON trackPlay.blobID = blob.id
                    WHERE blob.stored AND EXISTS (SELECT 1 FROM syncEntry WHERE blobID = blob.id) AND NOT EXISTS (
                        SELECT 1 FROM syncEntry JOIN source ON source.id = syncEntry.sourceID
                        WHERE syncEntry.blobID = blob.id AND (source.kind IN ('documents', 'opened') OR EXISTS (
                            SELECT 1 FROM json_each(source.keptFolders) AS kept
                            WHERE kept.value = '' OR syncEntry.path = kept.value
                                OR substr(syncEntry.path, 1, length(kept.value) + 1) = kept.value || '/')))
                    """
            ).map { row in
                (
                    Blob(id: row["id"], size: row["size"], fileExtension: row["fileExtension"]),
                    (row["lastPlayedAt"] as Double?).map(Date.init(timeIntervalSince1970:))
                )
            }
        }
        return rows.map { blob, lastPlayedAt in
            // ponytail: the file's date stands for its download; a column set on store if it ever drifts (a restore).
            let date = try? blobs.url(for: blob).resourceValues(forKeys: [.contentModificationDateKey])
            return CachedTrack(
                id: blob.id, size: blob.size, lastPlayedAt: lastPlayedAt,
                downloadedAt: date?.contentModificationDate ?? .distantPast)
        }
    }

    /// The tracks to evict so `cached` fits in `limit` bytes and the device keeps `keepFree` bytes free, `free` being
    /// free now, the first to go first: those never listened to, the oldest download first, then those listened to
    /// least recently. Never one of `keeping`: playing, or next.
    public static func evictions(
        from cached: [CachedTrack], limit: Int64, free: Int64 = .max, keeping: Set<TrackID>
    ) -> [TrackID] {
        var excess = max(cached.reduce(0) { $0 + $1.size } - limit, keepFree - free)
        var evicted: [TrackID] = []
        let order = cached.sorted {
            switch ($0.lastPlayedAt, $1.lastPlayedAt) {
            case (nil, nil): $0.downloadedAt < $1.downloadedAt
            case (nil, _): true
            case (_, nil): false
            case (let a?, let b?): a < b
            }
        }
        for track in order where excess > 0 && !keeping.contains(track.id) {
            evicted.append(track.id)
            excess -= track.size
        }
        return evicted
    }

    /// What the cache leaves free on the device, whatever its size: room for the system, other apps and the next
    /// download.
    public static let keepFree: Int64 = 2_000_000_000

    /// Evicts `tracks` from the cache: their files go, in this sweep or the next (one waits while an import runs);
    /// their rows stay, so they're downloaded again as they play. Outside the queue of sync jobs, it deletes no row:
    /// a sync drops a renamed file's path before pointing its new one at the blob, which keeps its plays.
    public func evict(_ tracks: [TrackID]) async throws {
        guard !tracks.isEmpty else { return }
        try await database.writer.write { db in
            _ = try Blob.filter(ids: tracks).updateAll(db, Column("stored").set(to: false))
        }
        try await sweep(deletingBlobs: false)
    }
}
