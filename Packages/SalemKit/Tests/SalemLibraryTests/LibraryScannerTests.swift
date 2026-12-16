import Foundation
import GRDB
import SalemCore
import Testing

@testable import SalemLibrary

/// Scans a temporary folder standing in for Documents, with an in-memory database.
struct LibraryScannerTests {
    let documents: URL
    let scanner: LibraryScanner

    init() throws {
        let root = try temporaryDirectory()
        documents = root.appending(path: "Documents")
        try FileManager.default.createDirectory(at: documents, withIntermediateDirectories: true)
        scanner = LibraryScanner(
            database: try LibraryDatabase(DatabaseQueue()),
            blobs: BlobStore(directory: root.appending(path: "Library/blobs")),
            artwork: ArtworkStore(directory: root.appending(path: "Library/artwork")))
    }

    @Test func importsFLACAndM4A() async throws {
        try put("tagged.flac", at: "Album/01.flac")
        try put("tagged.m4a", at: "Album/02.m4a")
        try put("stereo24.flac", at: "Other/x.FLAC")
        try put("tagged.flac", at: "Album/notes.txt")  // not audio by its extension: ignored

        let report = try await scanner.scan(documents)
        #expect(report == LibraryScanner.Report(added: 3))
        let (blobs, tracks, paths) = try await contents()
        #expect(blobs.count == 3 && blobs.allSatisfy { $0.fileExtension == "m4a" })
        #expect(paths == ["Album/01.flac", "Album/02.m4a", "Other/x.FLAC"])
        for blob in blobs {
            #expect(FileManager.default.fileExists(atPath: scanner.blobs.url(for: blob).path))
        }
        let flac = try #require(tracks.first { $0.blobID == blobs.first { $0.size == 1_850 }?.id })
        #expect(flac.title == "Tíme ✓" && flac.trackNumber == 4 && flac.duration == 0.1)
        // The FLAC and the M4A fixtures embed the same PNG (stereo24 has none): two tracks, one cover.
        #expect(tracks.compactMap(\.artworkID).count == 2)
        #expect(try files(in: scanner.artwork.directory).count == 2)  // its two sizes
    }

    /// iOS's Inbox holds a file opened in Salem until the app moves it; only at the root, any other Inbox is music.
    @Test func theInboxIsLeftOut() async throws {
        try put("tagged.flac", at: "Inbox/a.flac")
        try put("tagged.flac", at: "Album/Inbox/b.flac")
        _ = try await scanner.scan(documents)
        #expect(try await contents().paths == ["Album/Inbox/b.flac"])
    }

    /// A file opened only to play (plan D33) plays from its own playlist but stays out of the library: lists, search,
    /// plays, the cache, other devices. Opening others replaces it; one also in the library keeps its file.
    @Test func aFileOpenedToPlayStaysOutOfTheLibrary() async throws {
        let database = scanner.database
        try put("tagged.flac", at: "Album/01.flac")
        _ = try await scanner.scan(documents)
        let documentsID = try #require(try await database.documentsSource().id)
        let inLibrary = try #require(try database.trackID(sourceID: documentsID, path: "Album/01.flac"))

        let (sourceID, paths, failures) = try await scanner.open(
            [try fixture("tagged.flac"), try fixture("tagged.m4a")], sourceName: "Opened")
        #expect(paths == ["tagged.flac", "tagged.m4a"] && failures.isEmpty)
        #expect(try database.trackID(sourceID: sourceID, path: "tagged.flac") == inLibrary)
        let opened = try #require(try database.trackID(sourceID: sourceID, path: "tagged.m4a"))

        #expect(try await database.sources().map(\.kind) == [.documents])
        #expect(try await database.sourcesWithFiles().map(\.kind) == [.documents])
        #expect(try await !database.search("Tíme").tracks.contains { $0.blobID == opened })
        let albumTracks = try await database.writer.read {
            try String.fetchAll($0, sql: "SELECT blobID FROM track WHERE \(Track.formsAlbum)")
        }
        #expect(albumTracks == [inLibrary])
        #expect(try await database.allFolders().allSatisfy { $0.sourceID != sourceID })
        #expect(try await database.folder(of: inLibrary)?.sourceID == documentsID)

        try database.recordPlay(of: opened, at: .now)
        try database.recordPlay(of: inLibrary, at: .now)
        #expect(try database.allPlays() == [inLibrary: 1])

        let playlist = try #require(try database.playlist(for: .folder(sourceID: sourceID, path: "")).id)
        var rng = SplitMix64(seed: 1)
        try database.save(
            QueueState(trackIDs: [opened], rules: PlaybackRules(), using: &rng), of: playlist, at: .now)
        #expect(try await database.recentlyPlayed().isEmpty)
        #expect(try await scanner.cachedTracks().isEmpty)
        let shared = try await database.sharedState(now: .now)
        #expect(shared.sources.isEmpty && shared.playlists.isEmpty)

        _ = try await scanner.open([try fixture("tagged.mp3")], sourceName: "Opened")
        #expect(try await database.syncEntries(of: sourceID).map(\.path) == ["tagged.mp3"])
        _ = try await scanner.scan(documents)  // its sweep deletes what nothing points to anymore
        #expect(try database.blob(opened) == nil && database.blob(inLibrary)?.stored == true)
    }

    @Test func aSecondScanWithoutChangesDoesNothing() async throws {
        try put("tagged.flac", at: "a.flac")
        _ = try await scanner.scan(documents)
        #expect(try await scanner.scan(documents) == LibraryScanner.Report(unchanged: 1))
    }

    @Test func theSameFileInTwoFoldersIsStoredOnce() async throws {
        try put("tagged.flac", at: "A/song.flac")
        try put("tagged.flac", at: "B/song.flac")
        _ = try await scanner.scan(documents)
        let (blobs, _, paths) = try await contents()
        #expect(blobs.count == 1 && paths.count == 2)
        #expect(try files(in: scanner.blobs.directory).count == 1)
    }

    @Test func removingAFileRemovesItsBlobAndCoverOnlyWhenNothingElseUsesThem() async throws {
        try put("tagged.flac", at: "A/song.flac")
        try put("tagged.flac", at: "B/song.flac")
        _ = try await scanner.scan(documents)

        try FileManager.default.removeItem(at: documents.appending(path: "A/song.flac"))
        #expect(try await scanner.scan(documents) == LibraryScanner.Report(unchanged: 1, removed: 1))
        #expect(try await contents().blobs.count == 1)

        try FileManager.default.removeItem(at: documents.appending(path: "B/song.flac"))
        #expect(try await scanner.scan(documents).removed == 1)
        let (blobs, tracks, paths) = try await contents()
        #expect(blobs.isEmpty && tracks.isEmpty && paths.isEmpty)
        #expect(try files(in: scanner.blobs.directory).isEmpty)
        #expect(try files(in: scanner.artwork.directory).isEmpty)
    }

    @Test func aChangedFileIsStoredAgain() async throws {
        try put("tagged.flac", at: "song.flac")
        _ = try await scanner.scan(documents)
        let before = try await contents().blobs
        try put("stereo24.flac", at: "song.flac")
        #expect(try await scanner.scan(documents).added == 1)
        let after = try await contents().blobs
        #expect(after.count == 1 && after != before)  // the old blob was released and swept
    }

    /// A retagged file (plan D8) keeps its history: its plays, its place in custom playlists and in saved queues.
    @Test func aChangedFileKeepsItsHistory() async throws {
        let database = scanner.database
        try put("tagged.flac", at: "song.flac")
        try put("tagged.m4a", at: "other.m4a")
        _ = try await scanner.scan(documents)
        let documentsID = try #require(try await database.documentsSource().id)
        let old = try #require(try database.trackID(sourceID: documentsID, path: "song.flac"))
        let other = try #require(try database.trackID(sourceID: documentsID, path: "other.m4a"))
        try database.recordPlay(of: old, at: Date(timeIntervalSince1970: 100))
        try database.recordPlay(of: old, at: Date(timeIntervalSince1970: 200))
        let playlist = try database.createPlaylist(named: "Mix")
        let playlistID = try #require(playlist.id)
        try database.add([other, old], to: playlist.source)
        var rng = SplitMix64(seed: 1)
        let queue = QueueState(trackIDs: [old, other], rules: PlaybackRules(), using: &rng)
        try database.save(queue, of: playlistID, at: .now)

        try put("stereo24.flac", at: "song.flac")
        _ = try await scanner.scan(documents)
        let new = try #require(try database.trackID(sourceID: documentsID, path: "song.flac"))
        #expect(new != old)
        #expect(try database.plays(of: new) == 2)
        #expect(try database.plays(of: old) == 0)
        let dated = try await database.writer.read {
            try Int.fetchOne($0, sql: "SELECT count(*) FROM play WHERE blobID = ?", arguments: [new])
        }
        #expect(dated == 2)
        #expect(try await database.customTrackIDs(of: playlist.source) == [other, new])
        #expect(try database.savedQueue(of: playlistID) == queue.renaming(old, to: new))
    }

    /// The old content still stored at another path keeps its history there.
    @Test func aChangedFileLeavesTheHistoryOfContentStillElsewhere() async throws {
        try put("tagged.flac", at: "A/song.flac")
        try put("tagged.flac", at: "B/song.flac")
        _ = try await scanner.scan(documents)
        let old = try #require(try await contents().blobs.first?.id)
        try scanner.database.recordPlay(of: old, at: .now)
        try put("stereo24.flac", at: "A/song.flac")
        _ = try await scanner.scan(documents)
        #expect(try scanner.database.plays(of: old) == 1)
    }

    /// A file on demand (plan D25) that changed on its server, after it was downloaded: read again, its provisional
    /// track takes the history, and passes it on at its next download.
    @Test func aChangedFileOnDemandKeepsItsHistory() async throws {
        let database = scanner.database
        try put("tagged.flac", at: "song.flac")
        _ = try await scanner.scan(documents)
        let documentsID = try #require(try await database.documentsSource().id)
        let old = try #require(try database.trackID(sourceID: documentsID, path: "song.flac"))
        try database.recordPlay(of: old, at: .now)

        let changed = try Data(contentsOf: fixture("stereo24.flac"))
        let file = LibraryScanner.File(
            url: nil, path: "song.flac", size: Int64(changed.count), modified: .distantFuture)
        #expect(try await scanner.importTags(of: file, sourceID: documentsID) { changed[$0] } == nil)
        let provisional = Blob.provisionalID(sourceID: documentsID, path: "song.flac")
        #expect(try database.trackID(sourceID: documentsID, path: "song.flac") == provisional)
        try await scanner.sweep()
        #expect(try database.plays(of: provisional) == 1)

        try put("stereo24.flac", at: "song.flac")
        _ = try await scanner.scan(documents)
        let new = try #require(try database.trackID(sourceID: documentsID, path: "song.flac"))
        #expect(!Blob.isProvisional(new))
        #expect(try database.plays(of: new) == 1)
    }

    @Test func aBadFileIsReportedAndTheRestIsImported() async throws {
        var corrupt = try Data(contentsOf: fixture("tagged.flac"))
        corrupt[corrupt.count - 100] ^= 0x01  // inside the last frame: its CRC-16 fails
        try corrupt.write(to: documents.appending(path: "bad.flac"))
        try put("tagged.m4a", at: "good.m4a")

        let report = try await scanner.scan(documents)
        #expect(report.added == 1 && report.failures.map(\.path) == ["bad.flac"])
        #expect(try await contents().paths == ["good.m4a"])
        #expect(try files(in: scanner.blobs.directory).count == 1)
    }

    /// A failed file isn't decoded again on every scan: skipped, and still reported, until it changes or a retry is
    /// asked for (pull to refresh).
    @Test func aFailedFileIsSkippedUntilItChangesOrIsRetried() async throws {
        let original = try Data(contentsOf: fixture("tagged.flac"))
        var corrupt = original
        corrupt[corrupt.count - 100] ^= 0x01
        let url = documents.appending(path: "bad.flac")
        // Whole seconds: setting a date back keeps only microseconds of what the file system stores.
        let modified = Date(timeIntervalSinceReferenceDate: 700_000_000)
        try corrupt.write(to: url)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        let first = try await scanner.scan(documents)
        #expect(first.failures.map(\.reason) == [.damaged])
        let source = try await scanner.database.documentsSource().id!
        #expect(try await scanner.skippedFiles(of: source) == first.failures)

        // Fixed in place with the same size and date: a scan can't tell, so it skips it with the same reason.
        try original.write(to: url)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        #expect(try await scanner.scan(documents).failures == first.failures)
        #expect(try await scanner.scan(documents, retryingFailures: true).added == 1)
        #expect(try await scanner.skippedFiles(of: source).isEmpty)
    }

    /// A server file changed in place with the same size and date has a new ETag: no longer skipped, as the planner
    /// already downloads it again. Without an ETag on either side, size and date decide.
    @Test func aFailedServerFileWithANewETagIsTriedAgain() async throws {
        var corrupt = try Data(contentsOf: fixture("tagged.flac"))
        corrupt[corrupt.count - 100] ^= 0x01
        let url = documents.appending(path: "bad.flac")
        try corrupt.write(to: url)
        let source = try await scanner.database.documentsSource().id!
        let date = Date(timeIntervalSinceReferenceDate: 700_000_000)
        func file(_ etag: String?) -> LibraryScanner.File {
            .init(url: url, path: "bad.flac", size: Int64(corrupt.count), modified: date, etag: etag)
        }
        let failure = try #require(try await scanner.importAlone(file("v1"), sourceID: source))
        #expect(try await scanner.previousFailure(of: file("v1"), sourceID: source, retryingFailures: false) == failure)
        #expect(try await scanner.previousFailure(of: file(nil), sourceID: source, retryingFailures: false) == failure)
        #expect(try await scanner.previousFailure(of: file("v2"), sourceID: source, retryingFailures: false) == nil)
    }

    /// Plan D25: the cache holds what's stored only from folders on demand; the first evicted are the tracks never
    /// listened to, oldest download first, then the least recently listened. Evicting deletes the file, not the row.
    @Test func theCacheEvictsTheLeastRecentlyListened() async throws {
        let documentsID = try await scanner.database.documentsSource().id!
        let server = try await scanner.database.writer.write { db in
            var server = Source(kind: .webdav, name: "S", url: URL(string: "https://s"), folders: ["Live", "Kept"])
            server.keptFolders = ["Kept"]
            try server.insert(db)
            return server.id!
        }
        // ID, where, downloaded at (seconds); "p" is only on its server.
        let tracks: [(String, [(SourceID, String)], TimeInterval)] = [
            ("old", [(server, "Live/old.flac")], 1), ("new", [(server, "Live/new.flac")], 2),
            ("heard", [(server, "Live/heard.flac")], 0), ("kept", [(server, "Kept/A/k.flac")], 0),
            ("both", [(server, "Live/b.flac"), (server, "Kept/b.flac")], 0), ("doc", [(documentsID, "d.flac")], 0),
            ("p", [(server, "Live/p.flac")], 0), ("Kept2", [(server, "Kept2/x.flac")], 0),  // not inside Kept
        ]
        try FileManager.default.createDirectory(at: scanner.blobs.directory, withIntermediateDirectories: true)
        try await scanner.database.writer.write { db in
            for (id, paths, downloaded) in tracks {
                let blob = Blob(id: id, size: 100, fileExtension: "m4a", stored: id != "p")
                try blob.insert(db)
                for (source, path) in paths {
                    try SyncEntry(sourceID: source, path: path, size: 100, modified: .now, blobID: id).insert(db)
                }
                guard blob.stored else { continue }
                let url = scanner.blobs.url(for: blob)
                try Data().write(to: url)
                try FileManager.default.setAttributes(
                    [.modificationDate: Date(timeIntervalSince1970: downloaded)], ofItemAtPath: url.path)
            }
        }
        try scanner.database.recordPlay(of: "heard", at: Date(timeIntervalSince1970: 5))

        let cached = try await scanner.cachedTracks()
        #expect(Set(cached.map(\.id)) == ["old", "new", "heard", "Kept2"])
        #expect(cached.first { $0.id == "heard" }?.lastPlayedAt == Date(timeIntervalSince1970: 5))

        let mine = cached.filter { $0.id != "Kept2" }
        #expect(LibraryScanner.evictions(from: mine, limit: 300, keeping: []) == [])
        #expect(LibraryScanner.evictions(from: mine, limit: 150, keeping: []) == ["old", "new"])
        #expect(LibraryScanner.evictions(from: mine, limit: 0, keeping: ["new"]) == ["old", "heard"])
        // Under the limit, but the device has less free than it must keep: 150 bytes short.
        let free = LibraryScanner.keepFree - 150
        #expect(LibraryScanner.evictions(from: mine, limit: 300, free: free, keeping: []) == ["old", "new"])

        // A sync running dropped a renamed file's path and points its new one at it next: evicting leaves it.
        try await scanner.database.writer.write { try Blob(id: "renamed", size: 100, fileExtension: "m4a").insert($0) }
        try scanner.database.recordPlay(of: "renamed", at: .now)
        try await scanner.evict(["old"])
        #expect(try scanner.database.plays(of: "renamed") == 1)
        #expect(try await scanner.database.writer.read { try Blob.fetchOne($0, id: "old") }?.stored == false)
        #expect(
            !FileManager.default.fileExists(
                atPath: scanner.blobs.url(for: Blob(id: "old", size: 0, fileExtension: "m4a")).path))
        #expect(Set(try await scanner.cachedTracks().map(\.id)) == ["new", "heard", "Kept2"])
    }

    /// The folders a server kept downloaded move to Keep Downloaded from the library, once, unshared (plan D31).
    @Test func aServersKeptFoldersMoveToTheLibrary() async throws {
        let database = scanner.database
        let server = try await database.writer.write { db in
            var server = Source(kind: .webdav, name: "S", url: URL(string: "https://s"), folders: ["Live", "Kept"])
            server.keptFolders = ["Kept"]
            try server.insert(db)
            return server.id!
        }
        try await database.writer.write { db in
            for (id, path, stored) in [
                ("k", "Kept/1.flac", true), ("c", "Live/1.flac", true), ("p", "Kept/2.flac", false),
            ] {
                try Blob(id: id, size: 100, fileExtension: "m4a", stored: stored).insert(db)
                try SyncEntry(sourceID: server, path: path, size: 100, modified: .now, blobID: id).insert(db)
            }
        }
        #expect(try await database.keptBytes() == 100)  // "c" is the cache's, "p" not downloaded
        try database.moveServersKeptFolders(rules: PlaybackRules())
        try database.moveServersKeptFolders(rules: PlaybackRules())
        #expect(try await database.keptBytes() == 100)
        #expect(try await database.keptSources() == [.folder(sourceID: server, path: "Kept")])
        #expect(try await database.source(server)?.keptFolders == [])
        #expect(try await database.kept(in: server).folders == ["Kept"])
    }

    /// Keep Downloaded from the library (plan D25): an album, a custom playlist and a folder inside a server's folder
    /// leave the cache, a sync downloads their tracks, and none of it is shared (D31).
    @Test func whatsKeptFromTheLibraryLeavesTheCache() async throws {
        let database = scanner.database
        let server = try await database.writer.write { db in
            var server = Source(kind: .webdav, name: "S", url: URL(string: "https://s"), folders: ["Live"])
            try server.insert(db)
            return server.id!
        }
        try FileManager.default.createDirectory(at: scanner.blobs.directory, withIntermediateDirectories: true)
        try await database.writer.write { db in
            for (id, path, album) in [
                ("alb", "Live/Album/1.flac", "A"), ("~\(server)/Live/Album/2.flac", "Live/Album/2.flac", "A"),
                ("mix", "Live/x.flac", "B"), ("sub", "Live/Sub/s.flac", "C"), ("loose", "Live/l.flac", "D"),
            ] {
                let blob = Blob(id: id, size: 100, fileExtension: "m4a", stored: !Blob.isProvisional(id))
                try blob.insert(db)
                try Track(blobID: id, album: album, duration: 1).insert(db)
                try SyncEntry(sourceID: server, path: path, size: 100, modified: .now, blobID: id).insert(db)
                if blob.stored { try Data().write(to: scanner.blobs.url(for: blob)) }
            }
        }
        let album = PlaylistSource.album(
            id: try #require(
                try await database.writer.read {
                    try String.fetchOne($0, sql: "SELECT albumKey FROM track WHERE blobID = 'alb'")
                }))
        let mix = try database.createPlaylist(named: "Mix").source
        try database.add(["mix"], to: mix)
        let sub = PlaylistSource.folder(sourceID: server, path: "Live/Sub")
        #expect(Set(try await scanner.cachedTracks().map(\.id)) == ["alb", "mix", "sub", "loose"])

        for source in [album, mix, sub] { try database.setKept(true, source) }
        #expect(try await scanner.cachedTracks().map(\.id) == ["loose"])
        #expect(try await database.keptSources() == [album, mix, sub])
        let kept = try await database.kept(in: server)
        #expect(kept.folders == ["Live/Sub"])
        #expect(kept.paths == ["Live/Album/1.flac", "Live/Album/2.flac", "Live/x.flac"])
        #expect(
            try await database.downloads(of: album)
                == LibraryDatabase.Downloads(downloaded: 1, total: 2, servers: [server]))
        let shared = try await database.sharedState(now: .now).playlists
        #expect(shared.keys.allSatisfy { $0.hasPrefix("custom/") })

        try database.setKept(false, album)  // its files stay, as the cache's
        #expect(Set(try await scanner.cachedTracks().map(\.id)) == ["alb", "loose"])
    }

    /// Keep Downloaded both ways: an album or custom playlist all inside a kept folder is kept with it, and a folder
    /// all in kept albums is kept with them; one partly outside isn't, and nothing is kept by itself.
    @Test func whatsKeptWithOthersIsKeptIndirectly() async throws {
        let database = scanner.database
        let server = try await database.writer.write { db in
            var server = Source(kind: .webdav, name: "S", url: URL(string: "https://s"), folders: ["Live"])
            try server.insert(db)
            return server.id!
        }
        try await database.writer.write { db in
            for (id, path, album) in [
                ("a1", "Live/A/1.flac", "A"), ("a2", "Live/A/2.flac", "A"), ("b", "Live/b.flac", "B"),
            ] {
                try Blob(id: id, size: 100, fileExtension: "m4a").insert(db)
                try Track(blobID: id, album: album, duration: 1).insert(db)
                try SyncEntry(sourceID: server, path: path, size: 100, modified: .now, blobID: id).insert(db)
            }
        }
        let album = PlaylistSource.album(
            id: try #require(
                try await database.writer.read {
                    try String.fetchOne($0, sql: "SELECT albumKey FROM track WHERE blobID = 'a1'")
                }))
        let inside = try database.createPlaylist(named: "Inside").source
        try database.add(["a1", "a2"], to: inside)
        let across = try database.createPlaylist(named: "Across").source
        try database.add(["a1", "b"], to: across)
        #expect(try await database.keptIndirectly() == [])

        let folder = PlaylistSource.folder(sourceID: server, path: "Live/A")
        try database.setKept(true, folder)
        #expect(try await database.keptIndirectly() == [album, inside])

        try database.setKept(false, folder)
        try database.setKept(true, album)
        #expect(try await database.keptIndirectly() == [folder])  // not "Live", which holds "b" too
    }

    /// Downloaded Only (plan D35): an album, artist, folder or source with nothing on this device is left out, and one
    /// partly here lists and counts only what is; search finds only that.
    @Test func downloadedOnlyLeavesOutWhatIsntHere() async throws {
        let database = scanner.database
        let server = try await database.writer.write { db in
            var server = Source(kind: .webdav, name: "S", url: URL(string: "https://s"), folders: [""])
            try server.insert(db)
            return server.id!
        }
        try await database.writer.write { db in
            for (id, path, album, stored) in [
                ("a1", "A/1.flac", "Alpha", true), ("a2", "A/2.flac", "Alpha", false), ("b", "B/1.flac", "Beta", false),
            ] {
                try Blob(id: id, size: 100, fileExtension: "m4a", stored: stored).insert(db)
                try Track(blobID: id, title: "Song \(id)", artist: album, album: album, duration: 1).insert(db)
                try SyncEntry(sourceID: server, path: path, size: 100, modified: .now, blobID: id).insert(db)
            }
        }
        #expect(try await database.albums().map(\.title) == ["Alpha", "Beta"])
        #expect(try await database.albums(downloadedOnly: true).map(\.trackCount) == [1])
        #expect(try await database.artists(downloadedOnly: true).map(\.name) == ["Alpha"])
        let top = try await database.contents(of: Folder(sourceID: server, path: ""), downloadedOnly: true)
        #expect(top.folders == ["A"] && top.playlist == ["a1"])
        #expect(
            try await database.contents(of: Folder(sourceID: server, path: "A"), downloadedOnly: true).tracks.count == 1
        )
        #expect(try await database.summary(of: .folder(sourceID: server, path: "B"), downloadedOnly: true) == nil)
        #expect(try await database.search("song", downloadedOnly: true).tracks.map(\.blobID) == ["a1"])
        #expect(try await database.search("beta", downloadedOnly: true).albums.isEmpty)
        #expect(try await database.allFolders(downloadedOnly: true).map(\.path) == ["A"])

        try await database.writer.write { try $0.execute(sql: "UPDATE blob SET stored = 0") }
        #expect(try await database.sourcesWithFiles(downloadedOnly: true).isEmpty)
        #expect(try await database.sourcesWithFiles().count == 1)
    }

    @Test func removingASourceRemovesItsMusic() async throws {
        try put("tagged.flac", at: "a.flac")
        try put("tagged.m4a", at: "b.m4a")
        _ = try await scanner.scan(documents)
        let source = try await scanner.database.documentsSource().id!
        let summary = try await scanner.database.summary(of: source)
        #expect(summary.files == 2 && summary.bytes > 0)

        try await scanner.database.remove(source)
        try await scanner.sweep()
        #expect(try await contents().blobs.isEmpty)
        #expect(try files(in: scanner.blobs.directory).isEmpty)
    }

    @Test func anIncompleteListingRemovesNothing() async throws {
        try put("tagged.flac", at: "Locked/a.flac")
        try put("tagged.m4a", at: "b.m4a")
        _ = try await scanner.scan(documents)

        let locked = documents.appending(path: "Locked")
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: locked.path) }
        try FileManager.default.removeItem(at: documents.appending(path: "b.m4a"))

        let report = try await scanner.scan(documents)
        #expect(!report.listingComplete && report.removed == 0)
        #expect(try await contents().paths == ["Locked/a.flac", "b.m4a"])
    }

    /// A file being imported when the app stopped may not be the one that stopped it (imports run in parallel, iOS
    /// ends apps in the background), so it goes again, alone, and once more if the app stops then. Stopped twice
    /// alone: skipped until it changes, or a retry is asked.
    @Test func aFileThatStoppedTheAppTwiceIsSkippedUntilARetry() async throws {
        try put("tagged.flac", at: "suspect.flac")
        try put("stereo24.flac", at: "once.flac")
        try put("tagged.m4a", at: "culprit.m4a")
        let files = scanner.listAudioFiles(in: documents).files
        let marks = [
            ("suspect.flac", nil), ("once.flac", LibraryScanner.importingAlone),
            ("culprit.m4a", LibraryScanner.importingAgain),
        ]
        let sourceID = try await scanner.database.writer.write { db in
            var source = Source(kind: .documents, name: "Documents")
            try source.insert(db)
            for (path, reason) in marks {
                let file = try #require(files.first { $0.path == path })
                try LibraryScanner.ImportAttempt(
                    sourceID: source.id!, path: path, size: file.size, modified: file.modified, reason: reason
                ).insert(db)
            }
            return source.id!
        }
        let culprit = try #require(files.first { $0.path == "culprit.m4a" })
        let once = try #require(files.first { $0.path == "once.flac" })
        #expect(try await scanner.previousFailure(of: once, sourceID: sourceID, retryingFailures: false) == nil)
        let skipped = [LibraryScanner.Failure(path: "culprit.m4a", reason: .stoppedTheApp)]
        #expect(try await scanner.skippedFiles(of: sourceID) == skipped)
        #expect(
            try await scanner.previousFailure(of: culprit, sourceID: sourceID, retryingFailures: false) == skipped[0])
        #expect(try await scanner.previousFailure(of: culprit, sourceID: sourceID, retryingFailures: true) == nil)

        let report = try await scanner.scan(documents)
        #expect(report.added == 2 && report.failures == skipped)
        let retried = try await scanner.scan(documents, retryingFailures: true)
        #expect(retried.added == 1 && retried.failures.isEmpty)
        let attempts = try await scanner.database.writer.read { try LibraryScanner.ImportAttempt.fetchCount($0) }
        #expect(attempts == 0)
    }

    /// The first import alone after a stop is marked as such; the next, as a second stop.
    @Test func eachStopAloneIsCounted() {
        #expect(LibraryScanner.marker(after: nil) == LibraryScanner.importingAlone)
        #expect(LibraryScanner.marker(after: "Not a FLAC file.") == LibraryScanner.importingAlone)
        #expect(LibraryScanner.marker(after: LibraryScanner.importingAlone) == LibraryScanner.importingAgain)
        #expect(LibraryScanner.marker(after: LibraryScanner.importingAgain) == LibraryScanner.importingAgain)
    }

    /// Imports run in parallel: copies of one file are still stored once (plan D8), whichever finishes first.
    @Test func copiesImportedAtOnceAreStoredOnce() async throws {
        for path in ["A/x.flac", "B/x.flac", "C/x.flac"] { try put("tagged.flac", at: path) }
        let report = try await scanner.scan(documents)
        #expect(report.added == 3 && report.failures.isEmpty)
        let (blobs, tracks, paths) = try await contents()
        #expect(blobs.count == 1 && tracks.count == 1 && paths.count == 3)
        #expect(try files(in: scanner.blobs.directory).count == 1)
    }

    @Test func leftoverFilesFromACrashAreSwept() async throws {
        try FileManager.default.createDirectory(at: scanner.blobs.directory, withIntermediateDirectories: true)
        let leftover = scanner.blobs.directory.appending(path: String(repeating: "0", count: 64) + ".m4a")
        try Data([1, 2, 3]).write(to: leftover)
        _ = try await scanner.scan(documents)
        #expect(!FileManager.default.fileExists(atPath: leftover.path))
    }

    /// A track listed before its file was stored (plan D25) takes its SHA-256 once it is: its custom playlists and
    /// saved queues follow, its tags are the file's, and nothing provisional is left, in search either.
    @Test func aProvisionalTrackTakesItsSHA256WhenStored() async throws {
        let provisional = try await provisional(at: "A/song.flac")
        let database = scanner.database
        let playlist = try database.createPlaylist(named: "Mix")
        let playlistID = try #require(playlist.id)
        try database.add(["gone", provisional], to: playlist.source)  // gone: a track no longer on this device
        var rng = SplitMix64(seed: 1)
        let rules = PlaybackRules()
        let queue = try #require(
            QueueState(trackIDs: ["gone", provisional], rules: rules, using: &rng).jump(to: provisional, rules: rules))
        try database.save(queue, of: playlistID, at: .now)

        try put("tagged.flac", at: "A/song.flac")
        _ = try await scanner.scan(documents)
        let (blobs, tracks, paths) = try await contents()
        let id = try #require(blobs.first?.id)
        #expect(blobs.count == 1 && blobs[0].stored && paths == ["A/song.flac"])
        #expect(tracks.map(\.blobID) == [id] && tracks[0].title == "Tíme ✓")
        #expect(try await database.customTrackIDs(of: playlist.source) == ["gone", id])
        #expect(try database.savedQueue(of: playlistID) == queue.renaming(provisional, to: id))
        #expect(try database.savedQueue(of: playlistID)?.current == id)
        let header = try await database.writer.read {
            try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM trackFTS WHERE trackFTS MATCH 'header'")
        }
        #expect(header == 0)
    }

    /// Two paths with the same content are two tracks until stored, then one; a playlist holding both keeps it once,
    /// where it came first.
    @Test func provisionalTracksWithTheSameContentBecomeOne() async throws {
        let first = try await provisional(at: "A/song.flac")
        let second = try await provisional(at: "B/song.flac")
        let playlist = try scanner.database.createPlaylist(named: "Mix")
        try scanner.database.add([second, "gone", first], to: playlist.source)
        try put("tagged.flac", at: "A/song.flac")
        try put("tagged.flac", at: "B/song.flac")
        _ = try await scanner.scan(documents)
        let (blobs, tracks, paths) = try await contents()
        let id = try #require(blobs.first?.id)
        #expect(blobs.count == 1 && tracks.count == 1 && paths.count == 2)
        #expect(try await scanner.database.customTrackIDs(of: playlist.source) == [id, "gone"])
    }

    /// A track evicted from the cache keeps its row and its plays (plan D25); stored again, its file is back.
    @Test func anEvictedTrackIsStoredAgain() async throws {
        try put("tagged.flac", at: "A/song.flac")
        _ = try await scanner.scan(documents)
        let blob = try #require(try await contents().blobs.first)
        try scanner.database.recordPlay(of: blob.id, at: .now)
        try await scanner.database.writer.write { try $0.execute(sql: "UPDATE blob SET stored = 0") }
        try FileManager.default.removeItem(at: scanner.blobs.url(for: blob))

        try put("tagged.flac", at: "B/song.flac")
        _ = try await scanner.scan(documents)
        #expect(try await contents().blobs == [blob])
        #expect(FileManager.default.fileExists(atPath: scanner.blobs.url(for: blob).path))
        let plays = try await scanner.database.writer.read { try Int.fetchOne($0, sql: "SELECT count FROM trackPlay") }
        #expect(plays == 1)
    }

    // MARK: Helpers

    /// A track not downloaded yet at `path` (plan D25), as the library lists it before its file: a provisional blob,
    /// its track and its path. Its date isn't the file's, so a scan imports the file put there.
    func provisional(at path: String) async throws -> TrackID {
        let sourceID = try #require(try await scanner.database.documentsSource().id)
        let id = Blob.provisionalID(sourceID: sourceID, path: path)
        try await scanner.database.writer.write { db in
            try Blob(id: id, size: 1, fileExtension: "m4a", stored: false).insert(db)
            try Track(blobID: id, title: "From the header", duration: 0.1).insert(db)
            try SyncEntry(sourceID: sourceID, path: path, size: 1, modified: .distantPast, blobID: id).insert(db)
        }
        return id
    }

    /// A fixture by file name, e.g. "tagged.flac".
    func fixture(_ name: String) throws -> URL {
        let base = try #require(Bundle.module.resourceURL).appending(path: "Fixtures")
        return base.appending(path: name)
    }

    /// Copies a fixture to `path` under Documents, replacing what's there.
    func put(_ name: String, at path: String) throws {
        let destination = documents.appending(path: path)
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.copyItem(at: fixture(name), to: destination)
    }

    func contents() async throws -> (blobs: [Blob], tracks: [Track], paths: [String]) {
        try await scanner.database.writer.read { db in
            (
                try Blob.fetchAll(db), try Track.fetchAll(db),
                try SyncEntry.order(Column("path")).fetchAll(db).map(\.path)
            )
        }
    }

    func files(in directory: URL) throws -> [String] {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
    }

    /// The sweep deletes files only with no import running and none started since it read the rows: a track
    /// downloaded to play is imported beside a sync (plan D25).
    @Test func theSweepWaitsForImports() throws {
        let imports = LibraryScanner.Imports()
        var swept = 0
        let started = try #require(imports.startedIfIdle)
        imports.begin()
        #expect(imports.startedIfIdle == nil)  // running as the rows are read: it may commit after
        imports.ifNoneSince(started) { swept += 1 }  // running
        imports.end()
        imports.ifNoneSince(started) { swept += 1 }  // started since
        imports.ifNoneSince(try #require(imports.startedIfIdle)) { swept += 1 }
        #expect(swept == 1)
    }
}
