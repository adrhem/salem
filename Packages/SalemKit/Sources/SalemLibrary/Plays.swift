import Foundation
import GRDB
import SalemCore

extension LibraryDatabase {
    /// Counts one play of `track`. The player calls it once per listen (`PlaybackController`).
    public func recordPlay(of track: TrackID, at date: Date) throws {
        try writer.write { db in
            try db.execute(
                sql: """
                    INSERT INTO trackPlay (blobID, count, lastPlayedAt) VALUES (?, 1, ?)
                    ON CONFLICT (blobID) DO UPDATE SET count = count + 1, lastPlayedAt = excluded.lastPlayedAt
                    """, arguments: [track, date.timeIntervalSince1970])
        }
    }

    /// How many times `track` was played.
    public func plays(of track: TrackID) throws -> Int {
        try writer.read {
            try Int.fetchOne($0, sql: "SELECT count FROM trackPlay WHERE blobID = ?", arguments: [track])
        }
            ?? 0
    }

    /// The plays of the tracks under each folder directly inside `folder` ("" for the top), by folder name. Folders
    /// never played aren't in it.
    public func plays(byFolderIn folder: String) async throws -> [String: Int] {
        let (low, high) = Self.pathRange(under: folder)
        let prefix = folder.isEmpty ? "" : folder + "/"
        return try await writer.read { db in
            var plays: [String: Int] = [:]
            let rows = try Row.fetchCursor(
                db,
                sql: """
                    SELECT syncEntry.path, trackPlay.count FROM syncEntry JOIN trackPlay ON trackPlay.blobID = syncEntry.blobID
                    WHERE \(Self.inDocuments) AND path >= ? AND path < ?
                    """, arguments: [low, high])
            while let row = try rows.next() {
                let path: String = row[0]
                let rest = path.dropFirst(prefix.count)
                guard let slash = rest.firstIndex(of: "/") else { continue }  // loose in `folder`, in no subfolder
                plays[String(rest[..<slash]), default: 0] += row[1]
            }
            return plays
        }
    }
}
