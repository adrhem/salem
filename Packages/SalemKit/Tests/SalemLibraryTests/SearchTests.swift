import Foundation
import GRDB
import Testing

@testable import SalemLibrary

/// Plan D4: FTS5 over title, artist, album and album artist, by word prefix, ignoring case and accents.
struct SearchTests {
    let library: LibraryDatabase

    init() throws {
        library = try .inMemory()
        let tracks = [
            Track(blobID: "t1", title: "Time", artist: "Pink Floyd", album: "The Dark Side of the Moon", duration: 1),
            Track(blobID: "t2", title: "Money", artist: "Pink Floyd", album: "The Dark Side of the Moon", duration: 1),
            Track(blobID: "t3", title: "Corazón Espinado", artist: "Santana", album: "Supernatural", duration: 1),
            Track(
                blobID: "t4", title: "Dark Matter", artist: "Other", albumArtist: "Various", album: "Mix", duration: 1),
        ]
        try library.writer.write { db in
            for track in tracks {
                try Blob(id: track.blobID, size: 1, fileExtension: "m4a").insert(db)
                try track.insert(db)
            }
        }
    }

    private func titles(_ text: String) async throws -> [String?] {
        try await library.search(text).tracks.map(\.title).sorted { ($0 ?? "") < ($1 ?? "") }
    }

    @Test func matchesWordPrefixesInAnyFieldIgnoringCaseAndAccents() async throws {
        #expect(try await titles("CORAZON") == ["Corazón Espinado"])
        #expect(try await titles("espi") == ["Corazón Espinado"])
        #expect(try await titles("pink ti") == ["Time"])  // artist and title, each a prefix
        #expect(try await titles("pink zz").isEmpty)
        #expect(try await titles("razon").isEmpty)  // inside a word, not a word start
    }

    @Test func albumsMatchOnTheirTitleOrArtistsNotOnSongTitles() async throws {
        // "dark" is in one album's title and in the other album's song title only.
        #expect(try await library.search("dark").albums.map(\.title) == ["The Dark Side of the Moon"])
        #expect(try await library.search("floyd").albums.map(\.trackCount) == [2])
        // Words in any order, skipping the ones in between.
        for text in ["dark side moon", "moon dark", "da si mo"] {
            #expect(try await library.search(text).albums.map(\.title) == ["The Dark Side of the Moon"])
        }
    }

    @Test func whatTheUserTypesIsNeverSyntax() async throws {
        for text in ["", "\"", "AND", "* (", "pink -floyd", "title:time"] {
            _ = try await library.search(text)  // must not throw a malformed MATCH expression
        }
        #expect(try await titles("\"pink\"") == ["Money", "Time"])
    }

    @Test func theIndexFollowsTheLibrary() async throws {
        try await library.writer.write { db in
            _ = try Blob.deleteOne(db, id: "t1")  // the track goes with its blob
            try Track(blobID: "t2", title: "Us and Them", artist: "Pink Floyd", duration: 1).update(db)
        }
        #expect(try await titles("pink") == ["Us and Them"])
        #expect(try await titles("money").isEmpty)
    }
}
