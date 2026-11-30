import Foundation
import GRDB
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
        try library.writer.write { db in
            for track in tracks {
                try Blob(id: track.blobID, size: 1, fileExtension: "m4a").insert(db)
                try track.insert(db)
            }
        }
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
