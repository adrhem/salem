import Foundation
import GRDB
import SalemCore
import Testing

@testable import SalemLibrary

/// Plan D14: an album is the album artist (else the artist) plus the album title, ignoring case.
struct AlbumsTests {
    let library: LibraryDatabase

    init() throws {
        library = try .inMemory()
        let tracks = [
            // Two discs, the tags in mixed case (non-ASCII too) and with a stray space: one album.
            Track(blobID: "b2", artist: "Bob", album: "Éxitos", discNumber: 1, trackNumber: 2, duration: 10),
            Track(blobID: "b1", artist: "Bob", album: "éxitos ", discNumber: 1, trackNumber: 1, duration: 10),
            Track(blobID: "b3", artist: "BOB", album: "ÉXITOS", discNumber: 2, trackNumber: 1, duration: 10),
            Track(blobID: "bx", artist: "Bob", album: "Éxitos", discNumber: 2, duration: 10),  // no number: last
            // A compilation: sorted under its album artist, not under one of its artists.
            Track(blobID: "v1", artist: "Zed", albumArtist: "Various", album: "Mix", trackNumber: 1, duration: 10),
            Track(blobID: "v2", artist: "Abe", albumArtist: "Various", album: "Mix", trackNumber: 2, duration: 10),
            // The same title by another artist is another album; without an album tag, no album.
            Track(blobID: "c1", artist: "Cat", album: "Éxitos", duration: 10),
            Track(blobID: "n1", artist: "Bob", duration: 10),
        ]
        try library.insertFiles(tracks)
    }

    @Test func groupsByAlbumArtistOrArtistAndTitle() async throws {
        let albums = try await library.albums()
        #expect(albums.map { $0.artist?.lowercased() } == ["bob", "cat", "various"])
        #expect(albums.map(\.trackCount) == [4, 1, 2] && albums.map(\.duration) == [40, 10, 20])
    }

    @Test func sortsByArtistOrTitleEitherWay() async throws {
        func order(_ order: AlbumOrder) async throws -> [String] {
            try await library.albums(order).map { "\($0.artist?.lowercased() ?? "")/\($0.title.lowercased())" }
        }
        #expect(try await order(.artist) == ["bob/éxitos", "cat/éxitos", "various/mix"])
        #expect(try await order(.artistDescending) == ["various/mix", "cat/éxitos", "bob/éxitos"])
        // Titles that differ only in case ("ÉXITOS", "Éxitos") aren't a tie: case decides before the artist does.
        #expect(try await order(.title).map { $0.split(separator: "/").last } == ["éxitos", "éxitos", "mix"])
        #expect(try await order(.titleDescending).first == "various/mix")
    }

    /// Plan D19: a folder hidden from albums (a playlist kept as a folder) makes no album or artist of its songs. A
    /// song also stored under its album's folder stays in that album; the songs are still found by search.
    @Test func aFolderHiddenFromAlbumsFormsNone() async throws {
        let source = Folder.documents("").sourceID
        let copies = [
            ("Albums/Bob/1.m4a", "b1"), ("Playlists/Mix/b1.m4a", "b1"), ("Playlists/Mix/b2.m4a", "b2"),
            ("Playlists/Mix/v1.m4a", "v1"), ("Playlists/Mix/v2.m4a", "v2"), ("Playlistsy/c1.m4a", "c1"),
        ]
        try await library.writer.write { db in
            _ = try SyncEntry.deleteAll(db)
            // Songs with no copy in this source: in a server's.
            var server = Source(kind: .webdav, name: "Server", url: URL(string: "https://s"))
            try server.insert(db)
            for blob in ["b3", "bx"] {
                try SyncEntry(sourceID: try #require(server.id), path: blob, size: 1, modified: .now, blobID: blob)
                    .insert(db)
            }
            for (path, blob) in copies {
                try SyncEntry(sourceID: source, path: path, size: 1, modified: .now, blobID: blob).insert(db)
            }
        }
        let playlists = Folder(sourceID: source, path: "Playlists")
        try await library.setHiddenFromAlbums(playlists, true)
        #expect(try await library.foldersHiddenFromAlbums() == [playlists])

        let albums = try await library.albums()
        #expect(albums.map { $0.artist?.lowercased() } == ["bob", "cat"] && albums.map(\.trackCount) == [3, 1])
        #expect(try await library.tracks(of: albums[0].id).map(\.blobID) == ["b1", "b3", "bx"])
        let found = try await library.search("various")
        #expect(found.artists.isEmpty && found.albums.isEmpty && found.tracks.count == 2)

        // The whole source: only the songs with no copy in it are left.
        try await library.setHiddenFromAlbums(Folder(sourceID: source, path: ""), true)
        #expect(try await library.albums().map(\.trackCount) == [2])
        try await library.setHiddenFromAlbums(Folder(sourceID: source, path: ""), false)
        #expect(try await library.foldersHiddenFromAlbums().isEmpty)
        #expect(try await library.albums().count == 3)
    }

    /// A track no path points to any more (its file changed on the server; the old one waits for the sweep) is in no
    /// album and found by no search, or an album playing during a sync lists it twice.
    @Test func aTrackNoPathPointsToIsInNoAlbum() async throws {
        try await library.writer.write { db in _ = try SyncEntry.filter(Column("blobID") == "b2").deleteAll(db) }
        let bob = try #require(try await library.albums().first)
        #expect(bob.trackCount == 3)
        #expect(try await library.tracks(of: bob.id).map(\.blobID) == ["b1", "b3", "bx"])
        #expect(try await library.search("bob").tracks.count == 4)  // b1, b3, bx, n1
    }

    @Test func anAlbumPlaysInDiscAndTrackOrder() async throws {
        let id = try #require(try await library.albums().first?.id)
        #expect(try await library.tracks(of: id).map(\.blobID) == ["b1", "b2", "b3", "bx"])
    }

    @Test func theKeyFollowsTheTags() {
        var track = Track(blobID: "t", artist: "Bob", album: "One", duration: 1)
        track.album = "Two"
        #expect(track.albumKey == Track(blobID: "u", artist: "bob", album: " TWO", duration: 1).albumKey)
        track.album = "  "
        #expect(track.albumKey == nil)
    }
}
