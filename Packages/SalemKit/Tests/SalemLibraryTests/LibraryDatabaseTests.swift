import Foundation
import GRDB
import Testing

@testable import SalemLibrary

/// The schema guarantees that sync and the scanner rely on (plan D4, D8).
struct LibraryDatabaseTests {
    let library: LibraryDatabase
    let sourceID: Int64

    /// Each test gets a fresh in-memory database with one source and one blob.
    init() throws {
        library = try LibraryDatabase(DatabaseQueue())
        sourceID = try library.writer.write { db in
            var source = Source(kind: .documents, name: "Documents")
            try source.insert(db)
            try Blob(id: "aa", size: 10, fileExtension: "m4a").insert(db)
            return try #require(source.id)
        }
    }

    @Test func aDatabaseOnDiskKeepsItsRows() throws {
        let url = try temporaryDirectory().appending(path: "Library/library.sqlite")
        try LibraryDatabase.open(at: url).writer.write { try Blob(id: "bb", size: 1, fileExtension: "m4a").insert($0) }
        #expect(try LibraryDatabase.open(at: url).writer.read(Blob.fetchCount) == 1)
    }

    @Test func roundTripsEveryRecord() throws {
        // A modification date with sub-millisecond digits, as file systems report them.
        let modified = Date(timeIntervalSinceReferenceDate: 786_000_000.123_456_7)
        let entry = SyncEntry(sourceID: sourceID, path: "A/B/01 x.flac", size: 10, modified: modified, blobID: "aa")
        let track = Track(
            blobID: "aa", title: "Time", discNumber: 1, trackNumber: 4, duration: 413.5,
            tags: ["ARTIST": ["One", "Two"], "REPLAYGAIN_TRACK_GAIN": ["-7.20 dB"]])
        try library.writer.write { db in
            try entry.insert(db)
            try track.insert(db)
        }
        #expect(try library.writer.read(SyncEntry.fetchOne) == entry)
        #expect(try library.writer.read(Track.fetchOne) == track)
        #expect(try library.writer.read { try Source.fetchOne($0, id: sourceID) }?.kind == .documents)
    }

    @Test func aPathNeedsAnExistingBlob() throws {
        #expect(throws: DatabaseError.self) {
            try library.writer.write { db in
                try SyncEntry(sourceID: sourceID, path: "x.flac", size: 1, modified: .now, blobID: "missing")
                    .insert(db)
            }
        }
    }

    @Test func aReferencedBlobCannotBeDeleted() throws {
        try library.writer.write { db in
            try SyncEntry(sourceID: sourceID, path: "x.flac", size: 10, modified: .now, blobID: "aa").insert(db)
        }
        #expect(throws: DatabaseError.self) {
            try library.writer.write { db in _ = try Blob.deleteOne(db, id: "aa") }
        }
    }

    @Test func deletingASourceDropsItsPathsAndKeepsTheBlobs() throws {
        try library.writer.write { db in
            try SyncEntry(sourceID: sourceID, path: "x.flac", size: 10, modified: .now, blobID: "aa").insert(db)
            _ = try Source.deleteOne(db, id: sourceID)
        }
        #expect(try library.writer.read(SyncEntry.fetchCount) == 0)
        // The blob is now unreferenced; deleting its file is the sweep's job (D8), not a cascade.
        #expect(try library.writer.read(Blob.fetchCount) == 1)
    }

    @Test func deletingABlobDropsItsTrack() throws {
        try library.writer.write { db in
            try Track(blobID: "aa", duration: 1).insert(db)
            _ = try Blob.deleteOne(db, id: "aa")
        }
        #expect(try library.writer.read(Track.fetchCount) == 0)
    }
}
