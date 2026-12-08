import Foundation
import SalemCore
import SalemLibrary
import Synchronization
import Testing

@testable import SalemSync

/// The center against in-memory servers (`FakeRemote`) and database.
@MainActor
struct SyncCenterTests {
    let library: LibraryScanner
    let calls = CallLog()
    let servers: [String: FakeRemote]
    let center: SyncCenter

    init() async throws {
        let directory = URL.temporaryDirectory.appending(path: "center-\(UUID().uuidString)")
        library = LibraryScanner(
            database: try LibraryDatabase.inMemory(), blobs: BlobStore(directory: directory.appending(path: "blobs")),
            artwork: ArtworkStore(directory: directory.appending(path: "artwork")))
        let calls = calls
        servers = Dictionary(
            uniqueKeysWithValues: ["A", "B"].map { name in
                (name, FakeRemote(name: name) { calls.append($0) })
            })
        let servers = servers
        center = SyncCenter(library: library, documents: directory.appending(path: "Documents")) { source in
            try #require(servers[source.name])
        }
    }

    /// Two servers asked at once: the second starts once the first is done.
    @Test func runsOneJobAtATime() async throws {
        for (name, server) in servers {
            for track in ["1", "2"] { server.put("Music/\(name)\(track).m4a", Data("x\(name)\(track)".utf8)) }
        }
        let a = try await add("A")
        let b = try await add("B")
        async let first: Void = center.sync(a)
        async let second: Void = center.sync(b)
        _ = await (first, second)

        let owners = calls.all.map { $0.prefix(1) }
        #expect(owners.count == 6)  // a listing and two downloads each
        #expect(owners == owners.sorted() || owners == owners.sorted().reversed())
        #expect(center.states.isEmpty)
        for source in [a, b] {
            guard case .finished(let report) = center.outcomes[source.id!] else { return #expect(Bool(false)) }
            #expect(report.failures.count == 2)  // not audio: downloaded, then refused
        }
    }

    @Test func askingTwiceWhileQueuedRunsOnce() async throws {
        let a = try await add("A")
        async let first: Void = center.sync(a)
        async let second: Void = center.sync(a)
        _ = await (first, second)
        #expect(calls.all == ["A list Music"])
        #expect(try await library.database.source(a.id!)?.syncedAt != nil)
    }

    /// No connection: the server syncs again once there's one it may use (cellular only doesn't count with Wi-Fi
    /// only on).
    @Test func noConnectionSyncsAgainWhenTheNetworkComesBack() async throws {
        let a = try await add("A")
        servers["A"]!.failFolder("Music", with: RemoteSourceError.unreachable)
        await center.sync(a)
        #expect(center.outcomes[a.id!] == .finished(.init(unlisted: ["Music"], stopped: .unreachable)))
        #expect(try await library.database.source(a.id!)?.syncedAt == nil)

        servers["A"]!.state.withLock { $0.failingFolders = [:] }
        center.networkChanged(available: true, expensive: true)  // cellular, Wi-Fi only
        center.networkChanged(available: false, expensive: false)
        center.networkChanged(available: true, expensive: false)
        for _ in 0..<100 where calls.all.count < 2 || !center.states.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(calls.all.count == 2)
        #expect(center.outcomes[a.id!] == .finished(.init()))
    }

    @Test func aServerWithoutAPasswordStopsAsUnauthorized() async throws {
        let center = SyncCenter(library: library, documents: URL.temporaryDirectory) { _ in
            throw RemoteSourceError.unauthorized
        }
        let a = try await add("A")
        await center.sync(a)
        #expect(center.outcomes[a.id!] == .finished(.init(stopped: .unauthorized)))
    }

    /// Out of background time: the job is cancelled, and stops between files, leaving none marked as importing (which
    /// would read as having stopped the app).
    @Test func runningOutOfBackgroundTimeStopsBetweenFiles() async throws {
        servers["A"]!.put("Music/a.m4a", Data("x".utf8))
        center.keepAlive = { cancel in
            cancel()
            return {}
        }
        let a = try await add("A")
        await center.sync(a)
        #expect(center.outcomes[a.id!] == nil && center.states.isEmpty)
        let file = LibraryScanner.File(
            url: URL.temporaryDirectory, path: "Music/a.m4a", size: 1, modified: Date(timeIntervalSinceReferenceDate: 1)
        )
        #expect(try await library.previousFailure(of: file, sourceID: a.id!, retryingFailures: false) == nil)
        #expect(try await library.database.syncEntries(of: a.id!).isEmpty)
    }

    @Test func removingAServerDeletesItAndForgetsItsOutcome() async throws {
        let a = try await add("A")
        let b = try await add("B")
        await center.sync(b)
        async let job: Void = center.sync(a)
        async let removal: Void = center.remove(b)
        _ = await (job, removal)
        #expect(try await library.database.sources().map(\.name) == ["A"])
        #expect(center.outcomes[b.id!] == nil && center.outcomes[a.id!] != nil)
    }

    /// Paused: its downloads stop and nothing syncs it, until it's resumed. The app is told, to keep it.
    @Test func aPausedServerSyncsOnlyOnceResumed() async throws {
        var kept: [Set<SourceID>] = []
        center.onPausedChanged = { kept.append($0) }
        let a = try await add("A")
        await center.pause(a)
        await center.sync(a, retryingFailures: true)
        #expect(calls.all == ["A stop"])
        #expect(center.paused == [a.id!])

        await center.resume(a)
        #expect(calls.all == ["A stop", "A list Music"])
        #expect(kept == [[a.id!], []])
    }

    /// Paused while queued behind another server, then resumed: it syncs then, not at the next trigger.
    @Test func pausedWhileQueuedThenResumedSyncs() async throws {
        let (gate, open) = AsyncStream<Void>.makeStream()
        servers["B"]!.state.withLock { $0.gate = gate }
        let a = try await add("A")
        let b = try await add("B")
        let first = Task { await center.sync(b) }
        try await until { calls.all == ["B list Music"] }
        let second = Task { await center.sync(a) }
        try await until { center.states[a.id!] == .waiting }
        await center.pause(a)
        let resumed = Task { await center.resume(a) }
        try await until { center.states[a.id!] == .waiting }
        open.finish()
        _ = await (first.value, second.value, resumed.value)
        #expect(calls.all == ["B list Music", "A stop", "A list Music"])
    }

    /// Asked again while syncing (Sync Now, a saved edit), then paused or removed: it doesn't run once more.
    @Test func aSyncAskedAgainDoesntRunAfterAPauseOrARemoval() async throws {
        let (gate, open) = AsyncStream<Void>.makeStream()
        servers["A"]!.state.withLock { $0.gate = gate }
        let a = try await add("A")
        let b = try await add("B")
        let running = Task { await center.sync(a) }
        try await until { calls.all == ["A list Music"] }
        let again = Task { await center.sync(a, retryingFailures: true) }
        let queued = Task { await center.sync(b) }
        try await until { center.states[b.id!] == .waiting }
        await center.pause(a)
        await center.remove(b)
        open.finish()
        _ = await (running.value, again.value, queued.value)
        #expect(calls.all == ["A list Music", "A stop", "B stop"])
    }

    @Test func removingAServerStopsItsDownloads() async throws {
        let a = try await add("A")
        await center.remove(a)
        #expect(calls.all == ["A stop"])
    }

    /// Plan D25: tracks only on their server can't be downloaded offline, on cellular with Wi-Fi only, or from a
    /// server a download couldn't reach, until the network changes.
    @Test func whenTracksCanBeDownloaded() async throws {
        let a = try await add("A")
        let track = Blob.provisionalID(sourceID: a.id!, path: "Music/1.m4a")
        try await library.database.writer.write { db in
            try Blob(id: track, size: 1, fileExtension: "m4a", stored: false).insert(db)
            try SyncEntry(sourceID: a.id!, path: "Music/1.m4a", size: 1, modified: .now, blobID: track).insert(db)
        }
        var changes = 0
        center.onAvailabilityChanged = { changes += 1 }
        center.networkChanged(available: false, expensive: false)
        #expect(center.downloadBlocked(track) == "No network connection.")
        center.networkChanged(available: true, expensive: true)
        #expect(center.downloadBlocked(track) == "Download on Wi-Fi Only is on.")
        center.wifiOnly = false
        #expect(center.downloadBlocked(track) == nil)

        servers["A"]!.put("Music/1.m4a", Data("x".utf8))
        servers["A"]!.failDownload("Music/1.m4a", with: [RemoteSourceError.unreachable])
        await #expect(throws: RemoteSourceError.unreachable) { try await center.download(track) }
        #expect(center.downloadBlocked(track) == RemoteSourceError.unreachable.localizedDescription)
        center.networkChanged(available: true, expensive: false)
        #expect(center.downloadBlocked(track) == nil)
        // Offline; online but only cellular; Wi-Fi only off; the server out of reach; Wi-Fi, and the server back.
        #expect(changes == 7)
    }

    /// Plan D25: past its size, the cache evicts tracks of folders on demand, never the one playing or next.
    @Test func theCacheKeepsToItsSize() async throws {
        var a = try await add("A")
        a.keptFolders = []
        try await library.database.update(a)
        let source = a.id!
        try FileManager.default.createDirectory(at: library.blobs.directory, withIntermediateDirectories: true)
        try await library.database.writer.write { db in
            for id in ["playing", "other"] {
                let blob = Blob(id: id, size: 100, fileExtension: "m4a")
                try blob.insert(db)
                try SyncEntry(sourceID: source, path: "Music/\(id).m4a", size: 100, modified: .now, blobID: id).insert(
                    db)
                try Data().write(to: library.blobs.url(for: blob))
            }
        }
        center.freeSpace = { nil }
        // As the player still knows it: by its provisional ID, the download just stored as "playing".
        let provisional = Blob.provisionalID(sourceID: source, path: "Music/playing.m4a")
        center.keepInCache = { [provisional] }
        await center.trimCache()
        #expect(center.cacheUsed == 200)

        center.cacheLimit = 100
        await center.trimCache()
        #expect(center.cacheUsed == 100)
        #expect(try await library.cachedTracks().map(\.id) == ["playing"])

        center.keepInCache = { [] }
        await center.clearCache()
        #expect(center.cacheUsed == 0)
    }

    /// Waits for `condition`, up to a second.
    func until(_ condition: () -> Bool) async throws {
        for _ in 0..<100 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition())
    }

    func add(_ name: String) async throws -> Source {
        var source = Source(kind: .webdav, name: name, url: URL(string: "https://\(name).test/"), folders: ["Music"])
        source.keptFolders = source.folders
        source.id = try await library.database.add(source)
        return source
    }
}

/// Calls heard, in order. A class: a `Mutex` can't be copied, so it can't sit in a struct.
final class CallLog: Sendable {
    private let calls = Mutex<[String]>([])

    var all: [String] { calls.withLock { $0 } }

    func append(_ call: String) {
        calls.withLock { $0.append(call) }
    }
}
