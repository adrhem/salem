import Foundation
import GRDB
import SalemCore

extension LibraryDatabase {
    /// Counts one play of `track` and keeps its date. The player calls it once per listen (`PlaybackController`). A
    /// file opened only to play isn't in the library, and isn't counted (plan D33).
    public func recordPlay(of track: TrackID, at date: Date) throws {
        try writer.write { db in
            guard
                try Bool.fetchOne(
                    db,
                    sql: """
                        SELECT NOT EXISTS (SELECT 1 FROM syncEntry WHERE blobID = :id AND sourceID IN \(Source.openedIDs))
                          OR EXISTS (SELECT 1 FROM syncEntry WHERE blobID = :id AND sourceID NOT IN \(Source.openedIDs))
                        """, arguments: ["id": track])!
            else { return }
            try db.execute(
                sql: """
                    INSERT INTO trackPlay (blobID, count, lastPlayedAt) VALUES (?, 1, ?)
                    ON CONFLICT (blobID) DO UPDATE SET count = count + 1, lastPlayedAt = excluded.lastPlayedAt
                    """, arguments: [track, date.timeIntervalSince1970])
            try db.execute(
                sql: "INSERT INTO play (blobID, playedAt) VALUES (?, ?)",
                arguments: [track, date.timeIntervalSince1970])
        }
    }

    /// Every track's plays on every device (plan D31), those never played left out: what a shuffle weighs (Phase 10). One row per track played,
    /// so it stays small next to the library.
    public func allPlays() throws -> [TrackID: Int] {
        try writer.read { db in
            var plays: [TrackID: Int] = [:]
            let rows = try Row.fetchCursor(db, sql: "SELECT blobID, count FROM everyTrackPlay")
            while let row = try rows.next() { plays[row[0]] = row[1] }
            return plays
        }
    }

    /// The `limit` tracks played most over `period` up to `now`, with their plays: most played first, then the latest
    /// played (plan D23), on every device (D31). All time counts every play, those from before dates were kept (`trackPlay`); a period counts
    /// the dated ones (`play`). Only tracks in the library: a file gone takes its plays with it.
    public func mostPlayed(_ period: PlayPeriod, now: Date, limit: Int = 100) async throws -> [(
        track: TrackID, plays: Int
    )] {
        try await writer.read { try Self.mostPlayed(period, now: now, limit: limit, $0) }
    }

    static func mostPlayed(_ period: PlayPeriod, now: Date, limit: Int, _ db: Database) throws -> [(
        track: TrackID, plays: Int
    )] {
        let start = period.start(now: now)?.timeIntervalSince1970
        let sql =
            start == nil
            ? """
            SELECT plays.blobID, count FROM everyTrackPlay AS plays JOIN track ON track.blobID = plays.blobID
            ORDER BY count DESC, lastPlayedAt DESC LIMIT ?
            """
            : """
            SELECT play.blobID, COUNT(*) FROM everyPlay AS play JOIN track ON track.blobID = play.blobID
            WHERE playedAt >= ? GROUP BY play.blobID ORDER BY COUNT(*) DESC, MAX(playedAt) DESC LIMIT ?
            """
        let arguments: StatementArguments = start.map { [$0, limit] } ?? [limit]
        return try Row.fetchAll(db, sql: sql, arguments: arguments).map { (track: $0[0], plays: $0[1]) }
    }

    /// How many times `track` was played.
    public func plays(of track: TrackID) throws -> Int {
        try writer.read {
            try Int.fetchOne($0, sql: "SELECT count FROM everyTrackPlay WHERE blobID = ?", arguments: [track])
        }
            ?? 0
    }

    /// The plays of the tracks under each folder directly inside `folder`, by folder name, each track once per folder
    /// even when it's stored in two of its subfolders (D8). Folders never played aren't in it.
    public func plays(byFolderIn folder: Folder) async throws -> [String: Int] {
        let (low, high) = Self.pathRange(under: folder.path)
        let prefix = folder.path.isEmpty ? "" : folder.path + "/"
        return try await writer.read { db in
            var plays: [String: Int] = [:]
            var counted = Set<[String]>()  // [folder, blob]
            let rows = try Row.fetchCursor(
                db,
                sql: """
                    SELECT syncEntry.path, plays.count, syncEntry.blobID
                    FROM syncEntry JOIN everyTrackPlay AS plays ON plays.blobID = syncEntry.blobID
                    WHERE sourceID = ? AND path >= ? AND path < ?
                    """, arguments: [folder.sourceID, low, high])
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

extension Array {
    /// These items (sorted by name) with the most played first, `plays` giving each name's; ties keep their order.
    public func sorted(byPlays plays: [String: Int], name: (Element) -> String) -> [Element] {
        // The offset breaks ties: `sorted` isn't guaranteed stable.
        enumerated().sorted { (plays[name($0.element)] ?? 0, -$0.offset) > (plays[name($1.element)] ?? 0, -$1.offset) }
            .map(\.element)
    }
}

extension [String] {
    /// These names (sorted by name) with the most played first, `plays` giving each name's; ties stay by name.
    public func sorted(byPlays plays: [String: Int]) -> [String] {
        sorted(byPlays: plays) { $0 }
    }
}
