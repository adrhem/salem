import Foundation
import GRDB
import SalemCore
import Testing

@testable import SalemLibrary

struct FolderContentsTests {
    let database: LibraryDatabase

    /// Artist/Album 1 and Artist/Album 2, a duplicate across them, and a loose track at the top.
    init() throws {
        database = try .inMemory()
        try database.writer.write { db in
            var source = Source(kind: .documents, name: "Documents")
            try source.insert(db)
            for (path, blob) in [
                ("Artist/Album 1/01.flac", "a"), ("Artist/Album 1/02.flac", "b"), ("Artist/Album 2/01.m4a", "c"),
                ("Artist/Album 2/bonus.m4a", "a"), ("Loose.m4a", "d"),
            ] {
                if try !Blob.exists(db, id: blob) {
                    try Blob(id: blob, size: 1, fileExtension: "m4a").insert(db)
                    try Track(blobID: blob, title: blob == "d" ? nil : blob.uppercased(), duration: 1).insert(db)
                }
                try SyncEntry(sourceID: source.id!, path: path, size: 1, modified: .now, blobID: blob).insert(db)
            }
        }
    }

    @Test func theTopShowsFoldersAndLooseTracks() async throws {
        let top = try await database.contents(of: .documents(""))
        #expect(top.folders == ["Artist"])
        #expect(top.tracks.map(\.path) == ["Loose.m4a"] && top.tracks.map(\.title) == ["Loose"])  // no title tag
        #expect(top.playlist == ["a", "b", "c", "d"])
    }

    @Test func anArtistFolderPlaysEveryAlbumWithEachTrackOnce() async throws {
        let artist = try await database.contents(of: .documents("Artist"))
        #expect(artist.folders == ["Album 1", "Album 2"] && artist.tracks.isEmpty)
        #expect(artist.playlist == ["a", "b", "c"])
        // As a list: the same tracks, each at its first path.
        let entries = try await database.entries(under: .documents("Artist"))
        #expect(
            entries.map(\.track.blobID) == artist.playlist && entries.first?.path.hasPrefix("Artist/Album 1/") == true)
        let album = try await database.contents(of: .documents("Artist/Album 2"))
        #expect(album.tracks.map(\.title) == ["C", "A"] && album.playlist == ["c", "a"])
    }

    @Test func aDecomposedAccentKeepsTheFolderItsOwnFiles() async throws {
        let folder = "Cafe\u{301}"  // "é" as e + combining accent: one Character, two Unicode scalars
        try await database.writer.write { db in
            let sourceID = try #require(try Source.fetchOne(db)?.id)
            for path in ["\(folder)/01.m4a", "\(folder)/Disc 2/01.m4a"] {
                try SyncEntry(sourceID: sourceID, path: path, size: 1, modified: .now, blobID: "a").insert(db)
            }
        }
        let cafe = try await database.contents(of: .documents(folder))
        #expect(cafe.folders == ["Disc 2"] && cafe.tracks.map(\.path) == ["\(folder)/01.m4a"])
    }

    @Test func withoutSubfoldersAFolderPlaysOnlyItsOwnTracks() async throws {
        let top = try await database.contents(of: .documents(""))
        #expect(top.trackIDs(includeSubfolders: false) == ["d"])
        #expect(top.trackIDs(includeSubfolders: true) == top.playlist)
        #expect(try await database.trackIDs(of: .folder(sourceID: 1, path: "Artist"), includeSubfolders: false) == [])
    }

    @Test func aTrackIsInTheFirstFolderThatHasIt() async throws {
        #expect(try await database.folder(of: "a") == .documents("Artist/Album 1"))
        #expect(try await database.folder(of: "d") == .documents(""))
        #expect(try await database.folder(of: "z") == nil)
    }

    @Test func aFolderNameThatPrefixesAnotherIsNotMixedUp() async throws {
        #expect(try await database.contents(of: .documents("Artist/Album")).playlist.isEmpty)
    }

    /// The same path on a server is another folder; a track in both is found in the first source.
    @Test func eachSourceHasItsOwnFolders() async throws {
        let server = try await database.add(Source(kind: .webdav, name: "Server"))
        try await database.writer.write { db in
            try Blob(id: "e", size: 1, fileExtension: "m4a").insert(db)
            try Track(blobID: "e", duration: 1).insert(db)
            for (path, blob) in [("Artist/Album 1/x.m4a", "e"), ("Other/y.m4a", "a")] {
                try SyncEntry(sourceID: server, path: path, size: 1, modified: .now, blobID: blob).insert(db)
            }
        }
        #expect(try await database.contents(of: .documents("Artist/Album 1")).playlist == ["a", "b"])
        #expect(try await database.contents(of: Folder(sourceID: server, path: "Artist/Album 1")).playlist == ["e"])
        #expect(try await database.folder(of: "a") == .documents("Artist/Album 1"))
        #expect(try await database.sourcesWithFiles().map(\.name) == ["Documents", "Server"])
        #expect(try await database.allFolders().filter { $0.path == "Artist" }.map(\.sourceID) == [1, server])
    }
}
