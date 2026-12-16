import Foundation
import GRDB
import SalemCore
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

        let top = try await first.contents(of: .documents(""))
        #expect(top.playlist.count == 500)  // the copies in Favorites are the same tracks
        #expect(top.folders.contains("Favorites") && top.folders.contains("Various Artists"))
    }

    @Test func everyCoverGetsBothFilesAsJPEG() throws {
        let library = try LibraryDatabase.inMemory()
        try library.fillSynthetic(tracks: 200)
        let artwork = ArtworkStore(directory: try temporaryDirectory())
        try artwork.fillSynthetic(for: library)
        let ids = try library.writer.read {
            try String.fetchAll($0, sql: "SELECT DISTINCT artworkID FROM track WHERE artworkID IS NOT NULL")
        }
        #expect(!ids.isEmpty)
        for id in ids {
            let thumbnail = try Data(contentsOf: artwork.thumbnailURL(for: id))
            #expect(thumbnail.starts(with: [0xFF, 0xD8]))  // JPEG
            #expect(FileManager.default.fileExists(atPath: artwork.url(for: id).path))
        }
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

        let top = try await library.contents(of: .documents(""))
        #expect(top.playlist.count == 20_000)
        let artist = try #require(top.folders.first { $0 != "Favorites" && $0 != "Various Artists" })
        let album = try #require(try await library.contents(of: .documents(artist)).folders.first)

        await time("top folder (\(top.folders.count) folders, every track)") {
            _ = try? await library.contents(of: .documents(""))
        }
        await time("artist folder") { _ = try? await library.contents(of: .documents(artist)) }
        await time("album folder") { _ = try? await library.contents(of: .documents("\(artist)/\(album)")) }
        let albums = try await library.albums()
        await time("album list (\(albums.count) albums)") { _ = try? await library.albums() }
        await time("album tracks") { _ = try? await library.tracks(of: albums[albums.count / 2].id) }
        await time("album list, Downloaded Only") { _ = try? await library.albums(downloadedOnly: true) }
        // After every library change, a download on demand included (plan D25).
        await time("kept indirectly") { _ = try? await library.keptIndirectly() }
        // As typed: one letter matches most of the library; then narrower, accent-free and two-word searches.
        for text in ["c", "cora", "corazon", "corazon amb", "zzz"] {
            let found = try await library.search(text)
            await time("search \"\(text)\" (\(found.albums.count) albums, \(found.tracks.count) tracks)") {
                _ = try? await library.search(text)
            }
        }
        // Playing the top folder ("All Music"): its queue is saved on every track change, on the main thread.
        var rng = SplitMix64(seed: 1)
        let queue = QueueState(trackIDs: top.playlist, rules: PlaybackRules(shuffle: true), using: &rng)
        let id = try #require(try library.playlist(for: .folder(sourceID: 1, path: "")).id)
        await time("save a 20,000-track queue") { try? library.save(queue, of: id, at: .now) }
        await time("read it back") { _ = try? library.savedQueue(of: id) }
        await time("check it's there") { _ = try? library.hasSavedQueue(id) }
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
