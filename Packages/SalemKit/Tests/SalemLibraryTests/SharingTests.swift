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

    /// An import tells what it took; the same one again, that nothing is new.
    @Test func anImportSaysWhatItTook() async throws {
        let folder = PlaylistSource.folder(sourceID: server.id!, path: "Rock")
        var rules = try phone.playlist(for: folder)
        rules.rules.shuffle = true
        try phone.update(rules)
        let road = try phone.createPlaylist(named: "Road").source
        try phone.add(["a1"], to: road)
        let gone = try phone.createPlaylist(named: "Gone").source
        let hidden = Folder(sourceID: server.id!, path: "Rock/A")
        try await phone.setHiddenFromAlbums(hidden, true)
        try await phone.notePreferences(["accentColor": .string("blue")], now: now)
        try phone.recordPlay(of: "a1", at: now)
        try phone.recordPlay(of: "a2", at: now)

        var expected = LibraryDatabase.Summary()
        expected.serversAdded = ["Home"]
        expected.playlistsCreated = ["Gone", "Road"]
        expected.playlistRulesChanged = 1
        expected.foldersHidden = ["Rock/A"]
        expected.settingsChanged = 1
        expected.tracksWithNewPlays = 2
        var summary = try await mac.apply(try await phone.sharedState(now: now), now: now).summary
        summary.playlistsCreated.sort()
        #expect(summary == expected)
        #expect(try await mac.apply(try await phone.sharedState(now: now), now: now).summary.isEmpty)

        var renamed = try #require(try await phone.source(server.id!))
        renamed.name = "NAS"
        try await phone.update(renamed)
        try phone.add(["a2"], to: road)
        try phone.deletePlaylist(gone)
        try await phone.setHiddenFromAlbums(hidden, false)
        expected = LibraryDatabase.Summary()
        expected.serversChanged = ["NAS"]
        expected.playlistsChanged = ["Road"]
        expected.playlistsDeleted = ["Gone"]
        expected.foldersShown = ["Rock/A"]
        #expect(try await mac.apply(try await phone.sharedState(now: now), now: now).summary == expected)

        try await phone.remove(server.id!)
        #expect(try await mac.apply(try await phone.sharedState(now: now), now: now).summary.serversRemoved == ["NAS"])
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

    /// The same server added on both devices before they synced: one source on each, under one ID.
    /// Keep Downloaded is each device's own: a server taken from another device plays on demand there.
    @Test func aServerFromAnotherDeviceKeepsNothingDownloaded() async throws {
        var kept = try #require(try await phone.source(server.id!))
        kept.keptFolders = ["Rock"]
        try await phone.update(kept)
        try await mac.apply(try await phone.sharedState(now: now), now: now)
        #expect(try await mac.sources().first { $0.sharedID == server.sharedID }?.keptFolders == [])
    }

    @Test func theSameServerAddedOnBothIsOne() async throws {
        var mine = Source(kind: .webdav, name: "NAS", url: server.url, user: "me", folders: ["Jazz"])
        mine.id = try await mac.add(mine)
        try await mac.apply(try await phone.sharedState(now: now), now: now)
        try await phone.apply(try await mac.sharedState(now: now), now: now)
        try await mac.apply(try await phone.sharedState(now: now), now: now)
        let (onPhone, onMac) = (try await phone.sources(), try await mac.sources())
        #expect(onPhone.count == 1 && onMac.count == 1)
        #expect(onPhone[0].sharedID == onMac[0].sharedID)
        #expect(onPhone[0].sharedID == min(server.sharedID, mine.sharedID))
    }

    /// Rules set on a playlist never played (it's created by the edit) are an edit like any other.
    @Test func theFirstRulesOfAPlaylistAreShared() async throws {
        let playlist = try phone.playlist(for: .album(id: "b"), rules: PlaybackRules(shuffle: true))
        try phone.update(playlist)
        #expect(try await phone.sharedState(now: now).playlists["album/b"]?.value?.rules.shuffle == true)
    }

    /// A stamp far ahead of this device's clock is ignored: it would beat every later edit.
    @Test func aStampFromTheFutureIsIgnored() async throws {
        var state = SharedState()
        state.preferences["accentColor"] = Stamped(
            .string("blue"), Stamp(date: now.addingTimeInterval(30 * 86_400), device: UUID()))
        #expect(try await mac.apply(state, now: now) == LibraryDatabase.SharedChanges())
    }

    /// A server removed on another device while the app couldn't remove it here is asked for again.
    @Test func aServerLeftBehindIsRemovedLater() async throws {
        try await mac.apply(try await phone.sharedState(now: now), now: now)
        let id = try #require(try await mac.sources().first?.id)
        try await phone.remove(server.id!)
        let removal = try await phone.sharedState(now: now)
        #expect(try await mac.apply(removal, now: now).removedSources == [id])
        #expect(try await mac.apply(removal, now: now).removedSources == [id])  // the app quit before removing it
        try await mac.remove(id)
        #expect(try await mac.sharedState(now: now).sources == removal.sources)  // not stamped again
    }

    /// A custom playlist's track on a server the Mac hasn't got is passed on, not dropped.
    @Test func aTrackOnAServerNotHereIsPassedOn() async throws {
        var state = SharedState()
        let track = SharedTrack(id: nil, source: "elsewhere", path: "Jazz/1.flac")
        state.playlists["custom/\(UUID())"] = Stamped(
            SharedPlaylist(rules: PlaybackRules(), listed: true, name: "Mix", tracks: [track]),
            Stamp(date: now, device: UUID()))
        try await mac.apply(state, now: now)
        #expect(try await mac.sharedState(now: now).playlists.values.first?.value?.tracks == [track])
    }

    /// What the phone played last reaches the Mac in the Mac's IDs, if later than anything the Mac played.
    @Test func whatPlaysOnOneDeviceIsTakenOnAnother() async throws {
        let rock = try #require(try phone.playlist(for: .folder(sourceID: server.id!, path: "Rock")).id)
        let queue = QueueState(trackIDs: ["a1", "a2"], order: [1, 0], position: 1, elapsed: 42)
        try phone.save(queue, of: rock, at: now.addingTimeInterval(-60))
        try await mac.apply(try await phone.sharedState(now: now), now: now)
        let id = try await macListsTheServer()

        let taken = try #require(try await mac.apply(try await phone.sharedState(now: now), now: now).queue)
        #expect(taken.source == .folder(sourceID: id, path: "Rock"))
        #expect(taken.state.trackIDs == ["~\(id)/Rock/A/1.flac", "~\(id)/Rock/A/2.flac"])
        #expect((taken.state.order, taken.state.position, taken.state.elapsed) == ([1, 0], 1, 42))
        #expect(taken.playedAt == now.addingTimeInterval(-60))

        // Played on the Mac since: the phone's isn't newer.
        let album = try #require(try mac.playlist(for: .album(id: "x")).id)
        try mac.save(queue, of: album, at: now)
        #expect(try await mac.apply(try await phone.sharedState(now: now), now: now).queue == nil)
    }

    /// A queue whose order names tracks it hasn't got (a damaged or made-up package) isn't taken.
    @Test func aBrokenQueueIsntTaken() async throws {
        let rock = try #require(try phone.playlist(for: .folder(sourceID: server.id!, path: "Rock")).id)
        try phone.save(QueueState(trackIDs: ["a1"], order: [0, 3], position: 0, elapsed: 0), of: rock, at: now)
        try await mac.apply(try await phone.sharedState(now: now), now: now)
        _ = try await macListsTheServer()
        #expect(try await mac.apply(try await phone.sharedState(now: now), now: now).queue == nil)
    }

    /// A queue of a server this device hasn't got isn't taken; nor one of a file opened only to play (D33).
    @Test func aQueueOfAServerNotHereIsntTaken() async throws {
        let rock = try #require(try phone.playlist(for: .folder(sourceID: server.id!, path: "Rock")).id)
        try phone.save(QueueState(trackIDs: ["a1"], order: [0], position: 0, elapsed: 0), of: rock, at: now)
        #expect(try await mac.apply(try await phone.sharedState(now: now).keeping([.playback]), now: now).queue == nil)

        let opened = try await phone.openedSource(named: "Opened")
        let played = try #require(try phone.playlist(for: .folder(sourceID: opened.id!, path: "")).id)
        try phone.save(QueueState(trackIDs: ["a1"], order: [0], position: 0, elapsed: 0), of: played, at: now)
        #expect(try await phone.sharedState(now: now).queues.isEmpty)
    }
}
