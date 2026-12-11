import Foundation
import GRDB
import SalemCore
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
        try library.insertFiles(tracks)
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

    /// The limit holds for each kind, not only songs: a short search lists a few of each.
    @Test func atMostLimitOfEachKind() async throws {
        let all = try await library.search("m")  // Moon and Mix; Money, Dark Matter and the tracks of both albums
        #expect(all.albums.count == 2 && all.tracks.count > 1)
        let few = try await library.search("m", limit: 1)
        #expect(few.albums.count == 1 && few.tracks.count == 1)
        #expect(try await library.search("pink", limit: 1).artists.count == 1)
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

    /// An artist is the one on the album: "other" only plays on the "Various" compilation, so no artist comes up.
    @Test func artistsAreAlbumArtistsWithTheirAlbums() async throws {
        let floyd = try #require(try await library.search("floy").artists.first)
        #expect(floyd.name == "Pink Floyd" && floyd.albumCount == 1)
        #expect(try await library.albums(by: floyd).map(\.title) == ["The Dark Side of the Moon"])
        #expect(try await library.search("other").artists.isEmpty)
        #expect(try await library.search("vari").artists.map(\.name) == ["Various"])
    }

    @Test func anAlbumLeadsToItsArtist() async throws {
        let floyd = try #require(try await library.search("floy").artists.first)
        let album = try #require(try await library.search("dark side").albums.first)
        #expect(try await library.artist(of: album.id) == floyd)
        #expect(try await library.artist(of: "\u{1F}untagged") == nil)
        #expect(try await library.artist(of: "gone\u{1F}album") == nil)
    }

    @Test func namesOutsideTheIndexMatchTheSameWay() {
        #expect("Pink Floyd - The Dark Side".matchesSearch("dark pink"))
        #expect("Corazón Espinado".matchesSearch("CORAZON es"))
        #expect(!"Corazón".matchesSearch("razon"))
        #expect(!"Anything".matchesSearch(""))
    }

    /// Find in a playlist: words across title, artist, album and subfolder; a blank query finds everything.
    @Test func aTrackIsFoundByAnyOfItsFields() {
        let track = Track(blobID: "t", title: "So What", artist: "Miles Davis", album: "Kind of Blue", duration: 1)
        #expect(track.isFound(by: "miles so"))
        #expect(track.isFound(by: "blue"))
        #expect(track.isFound(by: "1959", extra: "1959 - Kind of Blue"))
        #expect(track.isFound(by: " "))
        #expect(!track.isFound(by: "coltrane"))
    }

    /// The Artists shelf: album artists (else artists) by name, each with its albums; a compilation's own artists
    /// aren't listed.
    @Test func everyArtistIsListedByName() async throws {
        let artists = try await library.artists()
        #expect(artists.map(\.name) == ["Pink Floyd", "Santana", "Various"])
        #expect(artists.map(\.albumCount) == [1, 1, 1])
    }

    @Test func everyFolderIsListedOnce() async throws {
        try await library.writer.write { db in
            _ = try SyncEntry.deleteAll(db)
            let source = Folder.documents("").sourceID
            for (path, blob) in [("A/B/1.m4a", "t1"), ("A/B/2.m4a", "t2"), ("A/C/1.m4a", "t3"), ("Loose.m4a", "t4")] {
                try SyncEntry(sourceID: source, path: path, size: 1, modified: .now, blobID: blob).insert(db)
            }
        }
        #expect(try await library.allFolders().map(\.path) == ["A", "A/B", "A/C"])
    }

    @Test func whatTheUserTypesIsNeverSyntax() async throws {
        for text in ["", "\"", "AND", "* (", "pink -floyd", "title:time"] {
            _ = try await library.search(text)  // must not throw a malformed MATCH expression
        }
        #expect(try await titles("\"pink\"") == ["Money", "Time"])
    }

    @Test func theIndexFollowsTheLibrary() async throws {
        try await library.writer.write { db in
            _ = try SyncEntry.filter(Column("blobID") == "t1").deleteAll(db)
            _ = try Blob.deleteOne(db, id: "t1")  // the track goes with its blob
            try Track(blobID: "t2", title: "Us and Them", artist: "Pink Floyd", duration: 1).update(db)
        }
        #expect(try await titles("pink") == ["Us and Them"])
        #expect(try await titles("money").isEmpty)
    }
}
