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

    /// The plays of the tracks under each folder directly inside `folder` ("" for the top), by folder name, each track
    /// once per folder even when it's stored in two of its subfolders (D8). Folders never played aren't in it.
    public func plays(byFolderIn folder: String) async throws -> [String: Int] {
        let (low, high) = Self.pathRange(under: folder)
        let prefix = folder.isEmpty ? "" : folder + "/"
        return try await writer.read { db in
            var plays: [String: Int] = [:]
            var counted = Set<[String]>()  // [folder, blob]
            let rows = try Row.fetchCursor(
                db,
                sql: """
                    SELECT syncEntry.path, trackPlay.count, syncEntry.blobID
                    FROM syncEntry JOIN trackPlay ON trackPlay.blobID = syncEntry.blobID
                    WHERE \(Self.inDocuments) AND path >= ? AND path < ?
                    """, arguments: [low, high])
            while let row = try rows.next() {
                let path: String = row[0]
                let rest = path.dropFirst(prefix.count)
                guard let slash = rest.firstIndex(of: "/") else { continue }  // loose in `folder`, in no subfolder
                let name = String(rest[..<slash])
                if counted.insert([name, row[2]]).inserted { plays[name, default: 0] += row[1] }
            }
            return plays
        }
    }
}

extension [String] {
    /// These names (sorted by name) with the most played first, `plays` giving each name's; ties stay by name.
    public func sorted(byPlays plays: [String: Int]) -> [String] {
        // The offset breaks ties: `sorted` isn't guaranteed stable.
        enumerated().sorted { (plays[$0.element] ?? 0, -$0.offset) > (plays[$1.element] ?? 0, -$1.offset) }
            .map(\.element)
    }
}
