import Foundation
import GRDB
import Testing

@testable import SalemLibrary

struct SyntheticLibraryTests {
    @Test func theSameSeedGivesTheSameLibraryOnce() async throws {
        let (first, second) = (try LibraryDatabase.inMemory(), try LibraryDatabase.inMemory())
        try first.fillSynthetic(tracks: 500)
        try first.fillSynthetic(tracks: 500)  // already filled: adds nothing
        try second.fillSynthetic(tracks: 500)
        let tracks = { (library: LibraryDatabase) in
            try library.writer.read { try Track.order(Column("blobID")).fetchAll($0) }
        }
        #expect(try tracks(first) == tracks(second) && tracks(first).count == 500)

        let top = try await first.contents(of: "")
        #expect(top.playlist.count == 500)  // the copies in Favorites are the same tracks
        #expect(top.folders.contains("Favorites") && top.folders.contains("Various Artists"))
    }
}

/// `make bench`: times the browser's key queries on 20,000 made-up tracks, in a release build, and prints the
/// medians. Off in `make test`: timings on a shared CI machine say nothing.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["SALEM_BENCH"] != nil))
struct LibraryBenchmark {
    @Test func keyQueriesOn20000Tracks() async throws {
        // On disk like the app's (a DatabasePool in WAL mode), not in memory.
        let library = try LibraryDatabase.open(at: temporaryDirectory().appending(path: "library.sqlite"))
        print("fill: \(format(try ContinuousClock().measure { try library.fillSynthetic() }))")

        let top = try await library.contents(of: "")
        #expect(top.playlist.count == 20_000)
        let artist = try #require(top.folders.first { $0 != "Favorites" && $0 != "Various Artists" })
        let album = try #require(try await library.contents(of: artist).folders.first)

        await time("top folder (\(top.folders.count) folders, every track)") {
            _ = try? await library.contents(of: "")
        }
        await time("artist folder") { _ = try? await library.contents(of: artist) }
        await time("album folder") { _ = try? await library.contents(of: "\(artist)/\(album)") }
        // Provisional: step 2 settles the album query (decision A, album artist or artist + album name).
        await time("album list") {
            _ = try? await library.writer.read { db in
                try Row.fetchAll(
                    db,
                    sql: """
                        SELECT coalesce(albumArtist, artist) AS albumArtist, album, count(*) AS tracks, min(year),
                          min(artworkFile)
                        FROM track WHERE album IS NOT NULL
                        GROUP BY lower(coalesce(albumArtist, artist)), lower(album)
                        ORDER BY lower(coalesce(albumArtist, artist)), lower(album)
                        """
                ).count
            }
        }
        // Baseline before FTS5 (step 4): a full scan with LIKE, which ignores ASCII case only.
        await time("search, LIKE scan") {
            _ = try? await library.writer.read { db in
                try Row.fetchAll(
                    db,
                    sql: """
                        SELECT blobID, title, artist, album FROM track
                        WHERE title LIKE ?1 OR artist LIKE ?1 OR album LIKE ?1 OR albumArtist LIKE ?1
                        """, arguments: ["%cor%"]
                ).count
            }
        }
    }

    /// Runs `body` once to warm up, then `runs` times, and prints the median.
    private func time(_ label: String, runs: Int = 7, _ body: () async -> Void) async {
        await body()
        var durations: [Duration] = []
        for _ in 0..<runs { durations.append(await ContinuousClock().measure { await body() }) }
        print("\(label): \(format(durations.sorted()[runs / 2]))")
    }

    private func format(_ duration: Duration) -> String {
        duration.formatted(.units(allowed: [.milliseconds], fractionalPart: .show(length: 1)))
    }
}
