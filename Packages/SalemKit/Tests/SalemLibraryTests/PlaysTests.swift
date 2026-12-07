import Foundation
import GRDB
import SalemCore
import Testing

@testable import SalemLibrary

/// Plays per track, summed per album and per folder: what "Most Played" sorts by.
struct PlaysTests {
    let database: LibraryDatabase

    /// Two albums in two folders, and a loose track at the top.
    init() throws {
        database = try .inMemory()
        try database.writer.write { db in
            var source = Source(kind: .documents, name: "Documents")
            try source.insert(db)
            for (path, blob, album) in [
                ("A/1.m4a", "a1", "Alpha"), ("A/2.m4a", "a2", "Alpha"), ("B/1.m4a", "b1", "Beta"),
                ("Loose.m4a", "l", "Beta"),
            ] {
                try Blob(id: blob, size: 1, fileExtension: "m4a").insert(db)
                try Track(blobID: blob, artist: "Same", album: album, duration: 1).insert(db)
                try SyncEntry(sourceID: source.id!, path: path, size: 1, modified: .now, blobID: blob).insert(db)
            }
        }
    }

    @Test func eachPlayCounts() throws {
        #expect(try database.plays(of: "a1") == 0)
        try database.recordPlay(of: "a1", at: .now)
        try database.recordPlay(of: "a1", at: .now)
        #expect(try database.plays(of: "a1") == 2)
        let dates = try database.writer.read { try Double.fetchAll($0, sql: "SELECT playedAt FROM play") }
        #expect(dates.count == 2)  // each with its date
    }

    /// Most Played (plan D23): a period counts the plays inside it, most first, a tie the latest played first; all
    /// time counts every play.
    @Test func mostPlayedRanksThePlaysOfEachPeriod() async throws {
        let now = Date(timeIntervalSince1970: 100 * 86_400)
        let daysAgo = { (days: Double) in now.addingTimeInterval(-days * 86_400) }
        for (track, days) in [("a1", 40.0), ("a1", 40), ("a1", 40), ("a2", 20), ("a2", 2), ("b1", 1), ("l", 3)] {
            try database.recordPlay(of: track, at: daysAgo(days))
        }
        let ranking = { (period: PlayPeriod) in try await self.database.mostPlayed(period, now: now).map(\.track) }
        #expect(try await ranking(.week) == ["b1", "a2", "l"])  // one each in 7 days: the latest first
        #expect(try await ranking(.month) == ["a2", "b1", "l"])
        #expect(try await ranking(.allTime) == ["a1", "a2", "b1", "l"])
        #expect(try await database.mostPlayed(.allTime, now: now, limit: 2).map(\.plays) == [3, 2])
    }

    /// v6 keeps each track's last play from before it, with its date.
    @Test func playsFromBeforeKeepTheirLastDate() throws {
        let queue = try DatabaseQueue()
        try LibraryDatabase.migrator.migrate(queue, upTo: "v5")
        try queue.write { db in
            // In SQL: `Blob` has columns this schema doesn't have yet (v7's `stored`).
            try db.execute(sql: "INSERT INTO blob (id, size, fileExtension) VALUES ('a', 1, 'm4a')")
            try db.execute(sql: "INSERT INTO trackPlay (blobID, count, lastPlayedAt) VALUES ('a', 5, 100)")
        }
        try LibraryDatabase.migrator.migrate(queue)
        let rows = try queue.read { try Row.fetchAll($0, sql: "SELECT blobID, playedAt FROM play") }
        #expect(rows.map { [$0[0] as String, String($0[1] as Double)] } == [["a", "100.0"]])
    }

    @Test func albumsSortByTheirTracksPlaysUnplayedLast() async throws {
        #expect(try await database.albums(.plays).map(\.title) == ["Alpha", "Beta"])  // no plays: by artist, title
        try database.recordPlay(of: "b1", at: .now)
        #expect(try await database.albums(.plays).map(\.title) == ["Beta", "Alpha"])
        for track in ["a1", "a2"] { try database.recordPlay(of: track, at: .now) }
        #expect(try await database.albums(.plays).map(\.title) == ["Alpha", "Beta"])  // 2 plays over 1
    }

    @Test func foldersSumThePlaysUnderThem() async throws {
        for track in ["a1", "a2", "a2", "l"] { try database.recordPlay(of: track, at: .now) }
        #expect(try await database.plays(byFolderIn: .documents("")) == ["A": 3])  // the loose track is in no folder
        #expect(try await database.plays(byFolderIn: .documents("A")).isEmpty)  // its tracks are loose in it
    }

    /// The same file in two subfolders of "A" is one track of "A" (D8): its plays count once there.
    @Test func aTrackStoredTwiceInAFolderCountsOnce() async throws {
        try await database.writer.write { db in
            let source = try #require(try Source.fetchOne(db))
            try SyncEntry(sourceID: source.id!, path: "A/Best of/1.m4a", size: 1, modified: .now, blobID: "a1").insert(
                db)
        }
        try database.recordPlay(of: "a1", at: .now)
        #expect(try await database.plays(byFolderIn: .documents("")) == ["A": 1])
        #expect(try await database.plays(byFolderIn: .documents("A")) == ["Best of": 1])
    }

    @Test func namesSortByPlaysThenStayByName() {
        let names = ["Alpha", "Beta", "Gamma", "Delta"]
        #expect(names.sorted(byPlays: ["Gamma": 5, "Beta": 1, "Delta": 1]) == ["Gamma", "Beta", "Delta", "Alpha"])
    }
}
