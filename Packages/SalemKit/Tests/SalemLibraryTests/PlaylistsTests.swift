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
        var album = try database.playlist(for: .folder(path: "Artist/Album"))
        #expect(try database.playlist(for: .folder(path: "Artist/Album")).id == album.id)
        #expect(try database.playlist(for: .folder(path: "Artist")).id != album.id)

        album.rules.shuffle = true
        try database.update(album)
        #expect(try database.playlist(for: .folder(path: "Artist/Album")).rules.shuffle)
    }

    @Test func theLatestSavedQueueIsRestored() throws {
        var rng = SplitMix64(seed: 1)
        let first = try #require(try database.playlist(for: .folder(path: "A")).id)
        let second = try #require(try database.playlist(for: .folder(path: "B")).id)
        var queue = QueueState(trackIDs: ["x", "y"], rules: PlaybackRules(), using: &rng)
        queue.elapsed = 83.25
        try database.save(queue, of: first, at: Date(timeIntervalSinceReferenceDate: 10))
        try database.save(queue, of: second, at: Date(timeIntervalSinceReferenceDate: 20))
        #expect(try database.lastPlayed()?.playlist.id == second)

        try database.save(queue, of: first, at: Date(timeIntervalSinceReferenceDate: 30))  // replaces its row
        let last = try #require(try database.lastPlayed())
        #expect(last.playlist.id == first && last.queue == queue)
        #expect(try database.savedQueue(of: second) == queue)
    }

    @Test func savingTheSecondLeavesTheRestOfTheQueue() throws {
        var rng = SplitMix64(seed: 1)
        let id = try #require(try database.playlist(for: .folder(path: "A")).id)
        var queue = QueueState(trackIDs: ["x", "y", "z"], rules: PlaybackRules(shuffle: true), using: &rng)
        try database.save(queue, of: id, at: Date(timeIntervalSinceReferenceDate: 10))
        try database.saveElapsed(61.5, of: id, at: Date(timeIntervalSinceReferenceDate: 20))
        queue.elapsed = 61.5
        #expect(try database.savedQueue(of: id) == queue)
    }
}
