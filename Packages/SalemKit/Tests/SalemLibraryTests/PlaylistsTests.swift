import Foundation
import SalemCore
import Testing

@testable import SalemLibrary

struct PlaylistsTests {
    let database: LibraryDatabase

    init() throws {
        database = try .inMemory()
    }

    @Test func aSourceHasOnePlaylistAndItsRulesPersist() throws {
        var album = try database.playlist(for: .folder(sourceID: 1, path: "Artist/Album"))
        #expect(try database.playlist(for: .folder(sourceID: 1, path: "Artist/Album")).id == album.id)
        #expect(try database.playlist(for: .folder(sourceID: 1, path: "Artist")).id != album.id)

        album.rules.shuffle = true
        try database.update(album)
        #expect(try database.playlist(for: .folder(sourceID: 1, path: "Artist/Album")).rules.shuffle)
    }

    @Test func theLatestSavedQueueIsRestored() throws {
        var rng = SplitMix64(seed: 1)
        let first = try #require(try database.playlist(for: .folder(sourceID: 1, path: "A")).id)
        let second = try #require(try database.playlist(for: .folder(sourceID: 1, path: "B")).id)
        var queue = QueueState(trackIDs: ["x", "y"], rules: PlaybackRules(), using: &rng)
        queue.elapsed = 83.25
        try database.save(queue, of: first, at: Date(timeIntervalSinceReferenceDate: 10))
        try database.save(queue, of: second, at: Date(timeIntervalSinceReferenceDate: 20))
        #expect(try database.lastPlayed()?.playlist.id == second)
        #expect(try database.hasSavedQueue(first) && !database.hasSavedQueue(first + 100))

        try database.save(queue, of: first, at: Date(timeIntervalSinceReferenceDate: 30))  // replaces its row
        let last = try #require(try database.lastPlayed())
        #expect(last.playlist.id == first && last.queue == queue)
        #expect(try database.savedQueue(of: second) == queue)
    }

    @Test func savingTheSecondLeavesTheRestOfTheQueue() throws {
        var rng = SplitMix64(seed: 1)
        let id = try #require(try database.playlist(for: .folder(sourceID: 1, path: "A")).id)
        var queue = QueueState(trackIDs: ["x", "y", "z"], rules: PlaybackRules(shuffle: true), using: &rng)
        try database.save(queue, of: id, at: Date(timeIntervalSinceReferenceDate: 10))
        try database.saveElapsed(61.5, of: id, at: Date(timeIntervalSinceReferenceDate: 20))
        queue.elapsed = 61.5
        #expect(try database.savedQueue(of: id) == queue)
    }

    @Test func aPlaylistIsSavedOnlyOnceCreated() throws {
        #expect(try database.savedPlaylist(for: .folder(sourceID: 1, path: "A")) == nil)
        let created = try database.playlist(for: .folder(sourceID: 1, path: "A"), rules: PlaybackRules(shuffle: true))
        #expect(try database.savedPlaylist(for: .folder(sourceID: 1, path: "A")) == created)
        #expect(created.rules.shuffle)  // created with the rules given: the app's defaults
    }

    /// The latest first, named after their folder or album, with a cover; a folder or album that's gone is left out.
    @Test func recentlyPlayedListsWhatIsStillThere() async throws {
        try await database.writer.write { db in
            var source = Source(kind: .documents, name: "Documents")
            try source.insert(db)
            for (path, blob, artwork) in [
                ("Artist/Album/01.m4a", "a", nil), ("Artist/Album/02.m4a", "b", "cover"), ("Loose.m4a", "c", nil),
            ] {
                try Blob(id: blob, size: 1, fileExtension: "m4a").insert(db)
                try Track(blobID: blob, artist: "Artist", album: "Album", duration: 1, artworkID: artwork).insert(db)
                try SyncEntry(sourceID: source.id!, path: path, size: 1, modified: .now, blobID: blob).insert(db)
            }
        }
        var rng = SplitMix64(seed: 1)
        let queue = QueueState(trackIDs: ["a"], rules: PlaybackRules(), using: &rng)
        let albumID = try #require(try await database.albums().first?.id)
        for (second, source) in [
            PlaylistSource.folder(sourceID: 1, path: "Artist/Album"), .folder(sourceID: 1, path: "Gone"),
            .album(id: albumID), .folder(sourceID: 1, path: ""),
        ].enumerated() {
            let id = try #require(try database.playlist(for: source).id)
            try database.save(queue, of: id, at: Date(timeIntervalSinceReferenceDate: Double(second)))
        }

        let recent = try await database.recentlyPlayed()
        #expect(recent.map(\.title) == ["Documents", "Album", "Album"])  // a source's top: its name
        #expect(recent.map(\.subtitle) == [nil, "Artist", "Artist"])
        #expect(recent.map(\.artworkID) == ["cover", "cover", "cover"])  // the first track with one
        #expect(
            recent[1].source == .album(id: albumID) && recent[2].source == .folder(sourceID: 1, path: "Artist/Album"))
    }
}
