import Foundation
import GRDB
import SalemCore
import Testing

@testable import SalemLibrary

/// Sync between devices (plan D31): a phone that downloaded a server's music and a Mac that plays it on demand.
struct SharingTests {
    let phone: LibraryDatabase
    let mac: LibraryDatabase
    let server: Source
    let now = Date(timeIntervalSince1970: 2_000_000_000)

    init() async throws {
        phone = try .inMemory()
        mac = try .inMemory()
        var server = Source(
            kind: .webdav, name: "Home", url: URL(string: "https://nas.local/music"), user: "me", folders: ["Rock"])
        server.id = try await phone.add(server)
        self.server = server
        let id = server.id!
        try await phone.writer.write { db in
            for (path, blob) in [("Rock/A/1.flac", "a1"), ("Rock/A/2.flac", "a2")] {
                try Blob(id: blob, size: 1, fileExtension: "m4a").insert(db)
                try Track(blobID: blob, album: "A", duration: 1).insert(db)
                try SyncEntry(sourceID: id, path: path, size: 1, modified: .now, blobID: blob).insert(db)
            }
        }
    }

    /// The Mac has the server, its paths known by provisional IDs (plan D25).
    func macListsTheServer() async throws -> SourceID {
        let id = try #require(try await mac.sources().first { $0.sharedID == server.sharedID }?.id)
        try await mac.writer.write { db in
            for path in ["Rock/A/1.flac", "Rock/A/2.flac"] {
                let blob = Blob.provisionalID(sourceID: id, path: path)
                try Blob(id: blob, size: 1, fileExtension: "flac", stored: false).insert(db)
                try Track(blobID: blob, album: "A", duration: 1).insert(db)
                try SyncEntry(sourceID: id, path: path, size: 1, modified: .now, blobID: blob).insert(db)
            }
        }
        return id
    }

    @Test func whatOneDeviceMadeArrivesOnAnother() async throws {
        let folder = PlaylistSource.folder(sourceID: server.id!, path: "Rock")
        var rules = try phone.playlist(for: folder)
        rules.rules.shuffle = true
        try phone.update(rules)
        try phone.setListed(true, folder)
        let road = try phone.createPlaylist(named: "Road").source
        try phone.add(["a2", "a1"], to: road)
        try await phone.setHiddenFromAlbums(Folder(sourceID: server.id!, path: "Rock/A"), true)
        try phone.recordPlay(of: "a1", at: now.addingTimeInterval(-3_600))
        try phone.recordPlay(of: "a1", at: now.addingTimeInterval(-60 * 86_400))  // too old for a period

        try await mac.apply(try await phone.sharedState(now: now), now: now)
        let id = try await macListsTheServer()
        try await mac.apply(try await phone.sharedState(now: now), now: now)

        let source = try #require(try await mac.source(id))
        #expect((source.name, source.url, source.user, source.folders) == (server.name, server.url, "me", ["Rock"]))
        let macFolder = PlaylistSource.folder(sourceID: id, path: "Rock")
        #expect(try mac.savedPlaylist(for: macFolder)?.rules.shuffle == true)
        #expect(try await mac.listedSources() == [macFolder, road])
        // Played on demand on the Mac: under the IDs the Mac knows them by.
        #expect(try await mac.customTrackIDs(of: road) == ["~\(id)/Rock/A/2.flac", "~\(id)/Rock/A/1.flac"])
        #expect(try await mac.foldersHiddenFromAlbums() == [Folder(sourceID: id, path: "Rock/A")])
        // The phone's plays count on the Mac once it has the file.
        try await mac.writer.write { db in
            try Blob(id: "a1", size: 1, fileExtension: "m4a").insert(db)
            try Track(blobID: "a1", album: "A", duration: 1).insert(db)
        }
        #expect(try mac.plays(of: "a1") == 2)
        #expect(try await mac.mostPlayed(.week, now: now).map(\.plays) == [1])
    }

    @Test func applyingTwiceChangesNothing() async throws {
        _ = try phone.createPlaylist(named: "Road")
        try phone.recordPlay(of: "a1", at: now)
        let state = try await phone.sharedState(now: now)
        try await mac.apply(state, now: now)
        let once = try await mac.sharedState(now: now)
        try await mac.apply(state, now: now)
        #expect(try await mac.sharedState(now: now) == once)
        #expect(try await mac.apply(state, now: now) == LibraryDatabase.SharedChanges())
        #expect(try await phone.apply(once, now: now) == LibraryDatabase.SharedChanges())
        #expect(
            try await phone.sharedState(now: now).merging(once) == once.merging(try await phone.sharedState(now: now)))
    }

    @Test func aDeletionTravelsAndALaterEditWins() async throws {
        let road = try phone.createPlaylist(named: "Road").source
        try await mac.apply(try await phone.sharedState(now: now), now: now)
        try phone.deletePlaylist(road)
        try await mac.apply(try await phone.sharedState(now: now), now: now)
        #expect(try mac.savedPlaylist(for: road) == nil)

        // A rule edited on the Mac after the phone's: the phone's older one doesn't undo it.
        let album = PlaylistSource.album(id: "a")
        var onPhone = try phone.playlist(for: album)
        onPhone.rules.repeatMode = .all
        try phone.update(onPhone)
        let older = try await phone.sharedState(now: now)
        var onMac = try mac.playlist(for: album)
        try await Task.sleep(for: .milliseconds(5))
        onMac.rules.repeatMode = .one
        try mac.update(onMac)
        try await mac.apply(older, now: now)
        #expect(try mac.savedPlaylist(for: album)?.rules.repeatMode == .one)
    }

    /// A playlist only played somewhere (its rules the defaults) takes another device's edited rules.
    @Test func playingAPlaylistIsNoEdit() async throws {
        let album = PlaylistSource.album(id: "a")
        var onPhone = try phone.playlist(for: album)
        onPhone.rules.shuffle = true
        try phone.update(onPhone)
        _ = try mac.playlist(for: album)  // played later on the Mac
        try await mac.apply(try await phone.sharedState(now: now), now: now)
        #expect(try mac.savedPlaylist(for: album)?.rules.shuffle == true)
    }

    @Test func preferencesChangedHereAreStampedAndTravel() async throws {
        try await phone.notePreferences(["accentColor": .string("blue")], now: now)
        let changed = try await mac.apply(try await phone.sharedState(now: now), now: now)
        #expect(changed.preferences == ["accentColor": .string("blue")])
        // The Mac sees the value it was given as already synced: not a change of its own.
        try await mac.notePreferences(["accentColor": .string("blue")], now: now.addingTimeInterval(1))
        #expect(try await mac.sharedState(now: now).preferences["accentColor"]?.stamp.device == phone.deviceID())
    }

    /// A server removed on one device goes from the others; one only re-saved with what it keeps downloaded isn't an edit.
    @Test func aRemovedServerGoesEverywhere() async throws {
        try await mac.apply(try await phone.sharedState(now: now), now: now)
        let before = try await phone.sharedState(now: now).sources
        var kept = try #require(try await phone.source(server.id!))
        kept.keptFolders = ["Rock"]
        try await phone.update(kept)
        #expect(try await phone.sharedState(now: now).sources == before)
        try await phone.remove(server.id!)
        let id = try #require(try await mac.sources().first { $0.sharedID == server.sharedID }?.id)
        #expect(try await mac.apply(try await phone.sharedState(now: now), now: now).removedSources == [id])
        // Until the app removes it, the deletion is what the Mac shares.
        #expect(try await mac.sharedState(now: now).sources[server.sharedID]?.value == nil)
    }

    /// A path a custom playlist named before it reached this device, downloaded directly: the playlist gets its track.
    @Test func aPathDownloadedLaterJoinsItsPlaylist() async throws {
        let road = try phone.createPlaylist(named: "Road").source
        try phone.add(["a1"], to: road)
        try await mac.apply(try await phone.sharedState(now: now), now: now)
        let id = try #require(try await mac.sources().first { $0.sharedID == server.sharedID }?.id)
        let playlistID = try #require(try mac.savedPlaylist(for: road)?.id)
        #expect(
            try await mac.writer.read {
                try String.fetchAll(
                    $0, sql: "SELECT blobID FROM playlistTrack WHERE playlistID = ?", arguments: [playlistID])
            } == ["~\(id)/Rock/A/1.flac"])
        try await mac.writer.write { db in
            try Blob(id: "a1", size: 1, fileExtension: "m4a").insert(db)
            try Track(blobID: "a1", album: "A", duration: 1).insert(db)
            try LibraryScanner.point(
                SyncEntry(sourceID: id, path: "Rock/A/1.flac", size: 1, modified: .now, blobID: "a1"), db)
        }
        #expect(try await mac.customTrackIDs(of: road) == ["a1"])
    }

    /// What a library held before sync was made on its device: it's shared, and Documents gets the ID every device
    /// gives its own.
    @Test func whatExistedBeforeIsShared() async throws {
        let queue = try DatabaseQueue()
        try LibraryDatabase.migrator.migrate(queue, upTo: "v8")
        try await queue.write { db in
            try db.execute(
                sql: """
                    INSERT INTO source (kind, name) VALUES ('documents', 'On This iPhone'), ('webdav', 'Home');
                    INSERT INTO hiddenFromAlbums (sourceID, path) VALUES (2, 'Live');
                    """)
            var playlist = Playlist(source: .album(id: "a"), rules: PlaybackRules(shuffle: true))
            try playlist.insert(db)
        }
        let library = try LibraryDatabase(queue)
        let state = try await library.sharedState(now: now)
        let home = try #require(try await library.sources().last)
        #expect(try await library.sources().first?.sharedID == Source.documentsSharedID)
        #expect(Array(state.sources.keys) == [home.sharedID])
        #expect(state.playlists["album/a"]?.value?.rules.shuffle == true)
        #expect(Array(state.hiddenFromAlbums.keys) == ["\(home.sharedID)/Live"])
    }
}
