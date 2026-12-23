import Foundation
import GRDB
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

    /// What a playlist's screen lists before it plays: its saved order, only when shuffled and resumed as it was.
    @Test func aSavedShuffledQueueIsListedOnlyWhenItResumes() async throws {
        var rng = SplitMix64(seed: 1)
        let source = PlaylistSource.folder(sourceID: 1, path: "A")
        var playlist = try database.playlist(for: source, rules: PlaybackRules(shuffle: true))
        let queue = QueueState(trackIDs: ["x", "y"], rules: playlist.rules, using: &rng)
        try database.save(queue, of: try #require(playlist.id), at: .now)
        #expect(try await database.savedShuffledQueue(of: source) == queue)
        playlist.rules.onReturn = .newCycle
        try database.update(playlist)
        #expect(try await database.savedShuffledQueue(of: source) == nil)
        #expect(try await database.savedShuffledQueue(of: .folder(sourceID: 1, path: "B")) == nil)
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

    /// Other devices take the queue played latest (plan D31): a save that played nothing keeps when it last played.
    @Test func onlyAPlayMovesWhenAQueueWasPlayed() throws {
        let id = try #require(try database.playlist(for: .folder(sourceID: 1, path: "A")).id)
        let queue = QueueState(trackIDs: ["x"], order: [0], position: 0, elapsed: 10)
        func playedAt() throws -> Double? {
            try database.writer.read { try Double.fetchOne($0, sql: "SELECT playedAt FROM playlistState") }
        }
        try database.save(queue, of: id, at: Date(timeIntervalSinceReferenceDate: 10))
        try database.save(queue, of: id, at: nil)  // a restore, a rescan
        try database.saveElapsed(10, of: id, at: Date(timeIntervalSinceReferenceDate: 20))  // paused
        try database.saveElapsed(15, of: id, at: nil)
        #expect(try playedAt() == 10 && database.savedQueue(of: id)?.elapsed == 15)
        try database.saveElapsed(20, of: id, at: Date(timeIntervalSinceReferenceDate: 30))
        #expect(try playedAt() == 30)
    }

    @Test func aPlaylistIsSavedOnlyOnceCreated() throws {
        #expect(try database.savedPlaylist(for: .folder(sourceID: 1, path: "A")) == nil)
        let created = try database.playlist(for: .folder(sourceID: 1, path: "A"), rules: PlaybackRules(shuffle: true))
        #expect(try database.savedPlaylist(for: .folder(sourceID: 1, path: "A")) == created)
        #expect(created.rules.shuffle)  // created with the rules given: the app's defaults
    }

    /// The latest first, named after their folder or album, with a cover; a folder or album that's gone is left out.
    @Test func recentlyPlayedListsWhatIsStillThere() async throws {
        try await addAlbum()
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

        let location = try #require(try await database.location(of: "b"))
        #expect(location.source == "Documents" && location.path == "Artist/Album/02.m4a")
        let recent = try await database.recentlyPlayed()
        #expect(recent.map(\.title) == ["Documents", "Album", "Album"])  // a source's top: its name
        #expect(recent.map(\.subtitle) == [nil, "Artist", "Artist"])
        #expect(recent.map(\.artworkID) == ["cover", "cover", "cover"])  // the first track with one
        #expect(
            recent[1].source == .album(id: albumID) && recent[2].source == .folder(sourceID: 1, path: "Artist/Album"))
        // At most `limit`, the gone one not counted.
        #expect(try await database.recentlyPlayed(limit: 2) == Array(recent.prefix(2)))
    }

    /// Documents with "Artist/Album" (tracks a and b, b with a cover) and a loose track c.
    private func addAlbum() async throws {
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
    }

    /// Playing adds nothing to the shelf (plan D20): only what was added, the latest played first, then the rest.
    @Test func theShelfListsOnlyWhatWasAdded() async throws {
        try await addAlbum()
        var rng = SplitMix64(seed: 1)
        let queue = QueueState(trackIDs: ["a"], rules: PlaybackRules(), using: &rng)
        let albumID = try #require(try await database.albums().first?.id)
        let album = PlaylistSource.folder(sourceID: 1, path: "Artist/Album")
        for (second, source) in [album, .album(id: albumID)].enumerated() {
            let id = try #require(try database.playlist(for: source).id)
            try database.save(queue, of: id, at: Date(timeIntervalSinceReferenceDate: Double(second)))
        }
        #expect(try await database.listedPlaylists().isEmpty)

        try database.setListed(true, .folder(sourceID: 1, path: ""), rules: PlaybackRules(shuffle: true))
        try database.setListed(true, album)
        try database.setListed(true, .folder(sourceID: 1, path: "Gone"))
        #expect(try await database.listedPlaylists().map(\.title) == ["Album", "Documents"])  // never played last
        #expect(try database.savedPlaylist(for: .folder(sourceID: 1, path: ""))?.rules.shuffle == true)
        #expect(try await database.listedSources().count == 3)  // gone, but still listed

        var stale = try database.playlist(for: album)  // a copy held while it plays
        stale.rules.repeatMode = .all
        try database.update(stale)
        try database.setListed(false, .folder(sourceID: 1, path: ""))
        #expect(try await database.listedPlaylists().map(\.title) == ["Album"])
        #expect(try database.savedQueue(of: try #require(stale.id)) == queue)  // taken off the shelf, not forgotten
    }

    /// v4 lists the folders played before it; albums and folders only given rules stay off the shelf.
    @Test func foldersPlayedBeforeTheShelfStayOnIt() async throws {
        let queue = try DatabaseQueue()
        try LibraryDatabase.migrator.migrate(queue, upTo: "v3")
        var rng = SplitMix64(seed: 1)
        let state = QueueState(trackIDs: ["a"], rules: PlaybackRules(), using: &rng)
        try await queue.write { db in
            for (source, played) in [
                (PlaylistSource.folder(sourceID: 1, path: "Played"), true),
                (.folder(sourceID: 1, path: "Rules"), false),
                (.album(id: "artist\u{1F}album"), true),
            ] {
                var playlist = Playlist(source: source, rules: PlaybackRules())
                try playlist.insert(db)
                if played { try PlaylistState(playlistID: playlist.id!, queue: state, playedAt: .now).insert(db) }
            }
        }
        let database = try LibraryDatabase(queue)
        #expect(try await database.listedSources() == [.folder(sourceID: 1, path: "Played")])
    }

    /// Made by hand and on the shelf; each track once, in the order given; one not on this device stays listed but
    /// isn't played; deleting it leaves the tracks in the library.
    @Test func aCustomPlaylistKeepsItsTracksInOrder() async throws {
        try await addAlbum()  // a and b (with a cover), and c
        let created = try database.createPlaylist(named: "Road Trip", rules: PlaybackRules(shuffle: true))
        let road = created.source
        #expect(try await database.listedPlaylists().map(\.title) == ["Road Trip"])
        #expect(try await database.summary(of: road)?.artworkID == nil)  // empty: no cover yet

        #expect(try database.add(["c", "gone", "a", "c"], to: road) == 3)  // "gone" isn't on this device
        #expect(try database.add(["a", "b"], to: road) == 1)
        #expect(try await database.customTrackIDs(of: road) == ["c", "gone", "a", "b"])
        #expect(try await database.trackIDs(of: road) == ["c", "a", "b"])  // what plays
        #expect(try await database.summary(of: road)?.artworkID == "cover")  // b's, the first with one
        #expect(try await database.tracks(["c", "gone", "a"]).keys.sorted() == ["a", "c"])

        try database.setTracks(["b", "gone", "b", "c"], of: road)  // reordered, a removed
        #expect(try await database.customTrackIDs(of: road) == ["b", "gone", "c"])
        #expect(try database.add(["a"], to: road) == 1)
        #expect(try await database.customTrackIDs(of: road) == ["b", "gone", "c", "a"])

        try database.renamePlaylist(road, to: "Night Drive")
        #expect(try await database.summary(of: road)?.title == "Night Drive")
        #expect(try database.savedPlaylist(for: road)?.rules.shuffle == true)

        let other = try database.createPlaylist(named: "Night Drive").source  // same name, another playlist
        #expect(other != road)
        try database.deletePlaylist(road)
        #expect(try await database.customTrackIDs(of: road) == nil)
        #expect(try await database.trackIDs(of: road) == nil)
        #expect(try await database.listedSources() == [other])
        #expect(try database.track("a") != nil)
        let rows = try await database.writer.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM playlistTrack") }
        #expect(rows == 0)
    }

    /// A folder's or a custom playlist's first four different covers, in path or playlist order: its 2×2 cover.
    @Test func aPlaylistCoverIsItsFirstFourDifferentCovers() async throws {
        try await database.writer.write { db in
            var source = Source(kind: .documents, name: "Documents")
            try source.insert(db)
            for (n, cover) in ["c1", "c1", nil, "c2", "c3", "c4", "c5"].enumerated() {
                try Blob(id: "t\(n)", size: 1, fileExtension: "m4a").insert(db)
                try Track(blobID: "t\(n)", album: cover, duration: 1, artworkID: cover).insert(db)
                try SyncEntry(sourceID: source.id!, path: "Mix/\(n).m4a", size: 1, modified: .now, blobID: "t\(n)")
                    .insert(db)
            }
        }
        #expect(
            try await database.summary(of: .folder(sourceID: 1, path: "Mix"))?.artworkIDs == ["c1", "c2", "c3", "c4"])

        let custom = try database.createPlaylist(named: "Few").source
        try database.add(["t6", "t2", "t0", "t1"], to: custom)
        #expect(try await database.summary(of: custom)?.artworkIDs == ["c5", "c1"])  // fewer than four: the first alone

        // Shuffled and played: the covers of its cycle, in the order it plays.
        let mix = PlaylistSource.folder(sourceID: 1, path: "Mix")
        let playlist = try database.playlist(for: mix, rules: PlaybackRules(shuffle: true))
        var rng = SplitMix64(seed: 1)
        var queue = QueueState(trackIDs: (0..<7).map { "t\($0)" }, rules: PlaybackRules(), using: &rng)
        queue.order = [6, 5, 2, 0, 4, 1, 3]
        try database.save(queue, of: try #require(playlist.id), at: .now)
        #expect(try await database.summary(of: mix)?.artworkIDs == ["c5", "c4", "c1", "c3"])
        // Cached on playlistState (v11), so shuffledCovers reads it without decoding the queue JSON.
        let cached = try await database.writer.read { db in
            try String.fetchOne(
                db, sql: "SELECT artworkIDs FROM playlistState WHERE playlistID = ?", arguments: [playlist.id])
        }
        #expect(cached == #"["c5","c4","c1","c3"]"#)
    }

    /// v11 (shuffled covers cache): migrating from v10 keeps every playlist, rule, track, play and saved queue intact,
    /// falls back to the queue while `artworkIDs` is NULL, and caches covers on the next save.
    @Test func migratingFromV10PreservesDataAndCachesShuffledCovers() async throws {
        let dbQueue = try DatabaseQueue()
        try LibraryDatabase.migrator.migrate(dbQueue, upTo: "v10")
        let shuffled = QueueState(trackIDs: ["t0", "t1", "t2", "t3"], order: [3, 2, 1, 0], position: 0, elapsed: 0)
        let playlistID: Int64 = try await dbQueue.write { db in
            var source = Source(kind: .documents, name: "Documents")
            try source.insert(db)
            for (n, cover) in ["c0", "c1", "c2", "c3"].enumerated() {
                try Blob(id: "t\(n)", size: 1, fileExtension: "flac").insert(db)
                try Track(blobID: "t\(n)", title: "Track \(n)", album: "Mix", duration: 10, artworkID: cover).insert(db)
                try SyncEntry(sourceID: source.id!, path: "Mix/\(n).flac", size: 1, modified: .now, blobID: "t\(n)")
                    .insert(db)
            }
            var playlist = Playlist(
                source: .folder(sourceID: source.id!, path: "Mix"),
                rules: PlaybackRules(shuffle: true, repeatMode: .all))
            try playlist.insert(db)
            let id = playlist.id!
            try db.execute(sql: "UPDATE playlist SET listed = 1 WHERE id = ?", arguments: [id])
            try PlaylistState(playlistID: id, queue: shuffled, playedAt: .now).insert(db)
            try db.execute(
                sql: "INSERT INTO trackPlay (blobID, count, lastPlayedAt) VALUES ('t0', 5, 100)")
            return id
        }

        let upgraded = try LibraryDatabase(dbQueue)
        let mix = PlaylistSource.folder(sourceID: 1, path: "Mix")
        #expect(try upgraded.savedPlaylist(for: mix)?.rules == PlaybackRules(shuffle: true, repeatMode: .all))
        #expect(try await upgraded.listedSources() == [mix])
        #expect(try upgraded.savedQueue(of: playlistID) == shuffled)
        #expect(try upgraded.allPlays()["t0"] == 5)
        // Pre-v11 state has artworkIDs == NULL and still resolves the shuffled covers via fallback.
        #expect(try await upgraded.summary(of: mix)?.artworkIDs == ["c3", "c2", "c1", "c0"])

        // Saving the queue populates artworkIDs so subsequent reads don't decode the queue JSON.
        try upgraded.save(shuffled, of: playlistID, at: .now)
        let cached = try await upgraded.writer.read { db in
            try String.fetchOne(
                db, sql: "SELECT artworkIDs FROM playlistState WHERE playlistID = ?", arguments: [playlistID])
        }
        #expect(cached == #"["c3","c2","c1","c0"]"#)
        #expect(try await upgraded.summary(of: mix)?.artworkIDs == ["c3", "c2", "c1", "c0"])
    }

    /// A cover that left the library (its album deleted, or a file's cover changed under the same ID) leaves the cached
    /// covers of the shuffled playlists holding it, with the sweep that deletes its files.
    @Test func aSweepRefreshesCachedCoversNoLongerInTheLibrary() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let scanner = LibraryScanner(
            database: database, blobs: BlobStore(directory: root.appending(path: "blobs")),
            artwork: ArtworkStore(directory: root.appending(path: "artwork")))
        try await database.writer.write { db in
            var source = Source(kind: .documents, name: "Documents")
            try source.insert(db)
            for n in 0..<6 {
                try Blob(id: "t\(n)", size: 1, fileExtension: "m4a").insert(db)
                try Track(blobID: "t\(n)", duration: 1, artworkID: "c\(n)").insert(db)
                try SyncEntry(sourceID: source.id!, path: "Mix/\(n).m4a", size: 1, modified: .now, blobID: "t\(n)")
                    .insert(db)
            }
        }
        let mix = PlaylistSource.folder(sourceID: 1, path: "Mix")
        let id = try #require(try database.playlist(for: mix, rules: PlaybackRules(shuffle: true)).id)
        let queue = QueueState(
            trackIDs: (0..<6).map { "t\($0)" }, order: [5, 4, 3, 2, 1, 0], position: 0, elapsed: 0)
        try database.save(queue, of: id, at: .now)
        #expect(try await database.summary(of: mix)?.artworkIDs == ["c5", "c4", "c3", "c2"])

        try await database.writer.write { db in
            try db.execute(sql: "DELETE FROM syncEntry WHERE blobID = 't4'")
            try db.execute(sql: "UPDATE track SET artworkID = 'new' WHERE blobID = 't3'")
        }
        try await scanner.sweep()
        #expect(try await database.summary(of: mix)?.artworkIDs == ["c5", "new", "c2", "c1"])
        #expect(try database.savedQueue(of: id) == queue)  // only its covers change
    }

    /// Retagging a provisional track on its server keeps the same ID; its cover changing refreshes the cached covers of
    /// shuffled playlists holding it even when the old cover is still used elsewhere or the track had no cover before.
    @Test func retaggingAProvisionalTrackRefreshesCachedCovers() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let scanner = LibraryScanner(
            database: database, blobs: BlobStore(directory: root.appending(path: "blobs")),
            artwork: ArtworkStore(directory: root.appending(path: "artwork")))
        let sourceID = try await database.add(Source(kind: .webdav, name: "NAS", url: URL(string: "https://nas")))
        let fixtures = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "Fixtures")
        let withoutCover = try Data(contentsOf: fixtures.appending(path: "stereo24.flac"))
        let withCover = try Data(contentsOf: fixtures.appending(path: "tagged.flac"))

        let path = "Mix/song.flac"
        let provisional = Blob.provisionalID(sourceID: sourceID, path: path)
        let first = LibraryScanner.File(url: nil, path: path, size: Int64(withoutCover.count), modified: .now)
        #expect(try await scanner.importTags(of: first, sourceID: sourceID) { withoutCover[$0] } == nil)
        try await database.writer.write { db in
            try Blob(id: "other", size: 1, fileExtension: "m4a").insert(db)
            try Track(blobID: "other", duration: 1, artworkID: "c1").insert(db)
            try SyncEntry(sourceID: sourceID, path: "Mix/other.m4a", size: 1, modified: .now, blobID: "other")
                .insert(db)
        }

        let mix = PlaylistSource.folder(sourceID: sourceID, path: "Mix")
        let id = try #require(try database.playlist(for: mix, rules: PlaybackRules(shuffle: true)).id)
        let queue = QueueState(trackIDs: [provisional, "other"], order: [0, 1], position: 0, elapsed: 0)
        try database.save(queue, of: id, at: .now)
        #expect(try await database.summary(of: mix)?.artworkIDs == ["c1"])

        // Same provisional ID gains a cover: cached covers refresh immediately, without waiting for a sweep.
        let updated = LibraryScanner.File(
            url: nil, path: path, size: Int64(withCover.count), modified: .distantFuture)
        #expect(try await scanner.importTags(of: updated, sourceID: sourceID) { withCover[$0] } == nil)
        let newCover = try #require(try database.track(provisional)?.artworkID)
        #expect(try await database.summary(of: mix)?.artworkIDs == [newCover, "c1"])
    }
}
