import AVFoundation
import Foundation
import SalemCore
import SalemLibrary
import Synchronization
import Testing

@testable import SalemSync

/// The runner against an in-memory server and database, with real blob and artwork stores in a temporary folder.
/// Downloads' badge counts the files left to download, never those whose tags are being read.
@Test func filesLeftCountsDownloadsOnly() {
    #expect(SyncRunner.Progress(files: 2, totalFiles: 5).filesLeft == 3)
    #expect(SyncRunner.Progress(files: 2, totalFiles: 5, readingTags: true).filesLeft == 0)
}

struct SyncRunnerTests {
    let server = FakeRemote()
    let library: LibraryScanner
    let sourceID: Int64

    init() async throws {
        let directory = URL.temporaryDirectory.appending(path: "sync-\(UUID().uuidString)")
        let database = try LibraryDatabase.inMemory()
        library = LibraryScanner(
            database: database, blobs: BlobStore(directory: directory.appending(path: "blobs")),
            artwork: ArtworkStore(directory: directory.appending(path: "artwork")))
        sourceID = try await database.add(Source(kind: .webdav, name: "Server"))
    }

    @Test func storesEachFileOnceThenFollowsChangesOnTheServer() async throws {
        let (one, two, three) = (try silence(frames: 4_410), try silence(frames: 8_820), try silence(frames: 13_230))
        server.put("Albums/A/1.m4a", one)
        server.put("Albums/A/2.m4a", two)
        server.put("Albums/A/cover.jpg", Data("not audio".utf8))
        server.put("Playlists/P/1.m4a", one)  // the same track in a playlist (plan D8.5)
        let progress = Mutex<[SyncRunner.Progress]>([])
        var first = runner()
        first.onProgress = { update in progress.withLock { $0.append(update) } }
        var report = try await first.sync()
        #expect(report == .init(added: 3))
        let total = Int64(one.count * 2 + two.count)
        #expect(progress.withLock { $0.map(\.files) } == [0, 1, 2, 3])
        #expect(progress.withLock { $0.last } == .init(files: 3, totalFiles: 3, bytes: total, totalBytes: total))
        #expect(try await paths() == ["Albums/A/1.m4a", "Albums/A/2.m4a", "Playlists/P/1.m4a"])
        #expect(try blobFiles() == 2)

        server.put("Albums/A/2.m4a", three, modified: 2)  // retagged
        server.rename("Playlists/P/1.m4a", to: "Playlists/P/one.m4a")
        server.remove("Albums/A/1.m4a")
        report = try await runner().sync()
        #expect(report == .init(added: 2, removed: 2))
        #expect(try await paths() == ["Albums/A/2.m4a", "Playlists/P/one.m4a"])
        #expect(try blobFiles() == 2)  // `one` survives the rename, `two` is replaced by `three`

        report = try await runner().sync()
        #expect(report == .init(unchanged: 2))
    }

    @Test func aPartialListingRemovesNothing() async throws {
        server.put("Albums/A/1.m4a", try silence(frames: 4_410))
        server.put("Albums/B/3.m4a", try silence(frames: 13_230))
        server.put("Playlists/P/2.m4a", try silence(frames: 8_820))
        _ = try await runner().sync()

        server.remove("Albums/A/1.m4a")
        server.failFolder("Playlists", with: URLError(.badServerResponse))
        let report = try await runner().sync()
        #expect(report == .init(unchanged: 1, unlisted: ["Playlists"]))
        #expect(try await paths() == ["Albums/A/1.m4a", "Albums/B/3.m4a", "Playlists/P/2.m4a"])
    }

    /// Three attempts, 1 and 2 seconds apart; a short download counts as a failed one. After the third, the file
    /// fails alone and the sync goes on.
    @Test func retriesADownloadThenGivesUpOnThatFileOnly() async throws {
        server.put("Albums/a.m4a", try silence(frames: 4_410))
        server.put("Albums/b.m4a", try silence(frames: 8_820))
        server.failDownload("Albums/a.m4a", with: [URLError(.badServerResponse)])  // then it comes short, twice
        server.state.withLock { $0.shortened = ["Albums/a.m4a"] }
        server.failDownload("Albums/b.m4a", with: Array(repeating: URLError(.badServerResponse), count: 3))

        var report = try await runner().sync()
        #expect(report.added == 0 && report.failures.map(\.path) == ["Albums/a.m4a", "Albums/b.m4a"])
        #expect(report.failures.map(\.reason) == [.server, .server])  // cut short; the server's error
        #expect(server.state.withLock { $0.waits }.sorted() == [.seconds(1), .seconds(1), .seconds(2), .seconds(2)])

        server.state.withLock { $0.shortened = [] }
        report = try await runner().sync()  // download failures aren't remembered: the next sync tries again
        #expect(report == .init(added: 2))
    }

    @Test func aWrongPasswordOrNoConnectionStopsTheSync() async throws {
        server.put("Albums/a.m4a", try silence(frames: 4_410))
        server.put("Albums/b.m4a", try silence(frames: 8_820))
        server.failFolder("Albums", with: RemoteSourceError.unauthorized)
        #expect(try await runner().sync() == .init(unlisted: ["Albums"], stopped: .unauthorized))

        server.state.withLock { $0.failingFolders = [:] }
        server.failDownload("Albums/a.m4a", with: Array(repeating: RemoteSourceError.unreachable, count: 3))
        // Every download started at once: b may arrive (and be stored) before a gives up, or be cancelled.
        #expect(try await runner().sync().stopped == .unreachable)
        #expect(server.state.withLock { $0.downloads }.filter { $0 == "Albums/a.m4a" }.count == 3)
        #expect(try await !paths().contains("Albums/a.m4a"))
    }

    @Test func downloadsNothingWhenItDoesntFit() async throws {
        let audio = try silence(frames: 4_410)
        server.put("Albums/a.m4a", audio)
        var runner = runner()
        runner.freeSpace = { Int64(audio.count) }  // the file fits, its remux beside it doesn't
        let needed = Int64(audio.count) * 2
        #expect(
            try await runner.sync() == .init(stopped: .notEnoughSpace(needed: needed, available: Int64(audio.count))))
        #expect(server.state.withLock { $0.downloads }.isEmpty)
    }

    /// A file that downloads fine but can't be stored isn't downloaded again until it changes, or the user retries.
    @Test func aFileThatCantBeStoredIsSkippedUntilItChanges() async throws {
        server.put("Albums/broken.m4a", Data("not audio".utf8))
        #expect(try await runner().sync().failures.map(\.path) == ["Albums/broken.m4a"])
        #expect(try await runner().sync().failures.map(\.path) == ["Albums/broken.m4a"])
        #expect(server.state.withLock { $0.downloads }.count == 1)

        _ = try await runner().sync(retryingFailures: true)
        #expect(server.state.withLock { $0.downloads }.count == 2)
        server.put("Albums/broken.m4a", Data("still not audio".utf8), modified: 2)
        _ = try await runner().sync()
        #expect(server.state.withLock { $0.downloads }.count == 3)
    }

    /// Plan D25: a folder on demand enters the library by its tags, read from the server, without its audio. Kept
    /// downloaded, its file is downloaded and its track takes its SHA-256.
    @Test func aFolderOnDemandEntersTheLibraryWithoutItsAudio() async throws {
        let audio = try silence(frames: 4_410)
        server.put("Albums/A/1.m4a", audio)
        #expect(try await runner(kept: []).sync() == .init(added: 1))
        #expect(server.state.withLock { $0.downloads }.isEmpty)
        let provisional = Blob.provisionalID(sourceID: sourceID, path: "Albums/A/1.m4a")
        let (blob, track) = try await library.database.writer.read { db in
            (try Blob.fetchOne(db, id: provisional), try Track.fetchOne(db, key: provisional))
        }
        #expect(blob?.stored == false && blob?.size == Int64(audio.count))
        #expect((track?.duration ?? 0) > 0 && track?.format?.codec == "ALAC")
        #expect(try await runner(kept: []).sync() == .init(unchanged: 1))

        #expect(try await runner(kept: ["Albums"]).sync() == .init(added: 1))
        #expect(server.state.withLock { $0.downloads } == ["Albums/A/1.m4a"])
        let blobs = try await library.database.writer.read { try Blob.fetchAll($0) }
        #expect(blobs.map(\.stored) == [true] && !Blob.isProvisional(blobs[0].id))
        #expect(try blobFiles() == 1)
    }

    /// Played on demand: downloaded and stored alone, it takes its SHA-256.
    @Test func aTrackOnDemandDownloadsToPlay() async throws {
        server.put("Albums/A/1.m4a", try silence(frames: 4_410))
        _ = try await runner(kept: []).sync()
        let entry = try #require(try await library.database.syncEntries(of: sourceID).first)
        let id = try await runner(kept: []).fetch(entry)
        #expect(!Blob.isProvisional(id) && server.state.withLock { $0.downloads } == ["Albums/A/1.m4a"])
        #expect(try library.database.blob(id)?.stored == true && blobFiles() == 1)
    }

    /// No connection while reading tags stops the sync before any download, and nothing is remembered as failed.
    @Test func noConnectionWhileReadingTagsStopsTheSync() async throws {
        server.put("Albums/a.m4a", try silence(frames: 4_410))
        server.put("Playlists/b.m4a", try silence(frames: 8_820))
        server.state.withLock { $0.readError = RemoteSourceError.unreachable }
        #expect(try await runner(kept: ["Playlists"]).sync() == .init(stopped: .unreachable))
        #expect(server.state.withLock { $0.downloads }.isEmpty)
        #expect(try await library.skippedFiles(of: sourceID).isEmpty)
    }

    // MARK: Helpers

    func runner(kept: [RemotePath] = ["Albums", "Playlists"]) -> SyncRunner {
        var runner = SyncRunner(
            remote: server, sourceID: sourceID, roots: ["Albums", "Playlists"], kept: kept, library: library)
        runner.freeSpace = { nil }
        runner.sleep = { [server] in server.wait($0) }
        return runner
    }

    func paths() async throws -> [String] {
        try await library.database.syncEntries(of: sourceID).map(\.path).sorted()
    }

    func blobFiles() throws -> Int {
        try FileManager.default.contentsOfDirectory(atPath: library.blobs.directory.path).count
    }

    /// `frames` of ALAC silence as .m4a bytes: other lengths, other content.
    func silence(frames: AVAudioFrameCount) throws -> Data {
        let url = URL.temporaryDirectory.appending(path: "silence-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatAppleLossless, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1,
            AVEncoderBitDepthHintKey: 16,
        ]
        do {  // the file is finished when it goes out of scope
            let file = try AVAudioFile(forWriting: url, settings: settings)
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames))
            buffer.frameLength = frames
            try file.write(from: buffer)
        }
        return try Data(contentsOf: url)
    }
}

/// A server made of a dictionary of files; folders are implied by their paths. Records downloads and waits.
final class FakeRemote: RemoteSource {
    struct State {
        var files: [RemotePath: (data: Data, modified: Date)] = [:]
        var failingFolders: [RemotePath: any Error] = [:]
        /// Thrown by the next downloads of a path, one per attempt.
        var downloadErrors: [RemotePath: [any Error]] = [:]
        /// Paths whose download comes one byte short.
        var shortened: Set<RemotePath> = []
        var downloads: [RemotePath] = []
        /// Thrown by every ranged read.
        var readError: (any Error)?
        var waits: [Duration] = []
        /// A listing waits until this stream finishes: to hold a job while another is asked for.
        var gate: AsyncStream<Void>?
    }

    let state = Mutex(State())
    /// Hears every call, `"<name> list <path>"` or `"<name> download <path>"`: to see two servers' calls in order.
    let name: String
    let record: @Sendable (String) -> Void

    init(name: String = "", record: @escaping @Sendable (String) -> Void = { _ in }) {
        self.name = name
        self.record = record
    }

    func put(_ path: RemotePath, _ data: Data, modified: TimeInterval = 1) {
        state.withLock { $0.files[path] = (data, Date(timeIntervalSinceReferenceDate: modified)) }
    }

    func remove(_ path: RemotePath) {
        state.withLock { _ = $0.files.removeValue(forKey: path) }
    }

    func rename(_ path: RemotePath, to new: RemotePath) {
        state.withLock { $0.files[new] = $0.files.removeValue(forKey: path) }
    }

    func failFolder(_ path: RemotePath, with error: any Error) {
        state.withLock { $0.failingFolders[path] = error }
    }

    func failDownload(_ path: RemotePath, with errors: [any Error]) {
        state.withLock { $0.downloadErrors[path] = errors }
    }

    func wait(_ duration: Duration) {
        state.withLock { $0.waits.append(duration) }
    }

    func list(_ path: RemotePath) async throws -> [RemoteEntry] {
        record("\(name) list \(path)")
        if let gate = state.withLock({ $0.gate }) {
            for await _ in gate {}
        }
        return try state.withLock { state in
            if let error = state.failingFolders[path] { throw error }
            let prefix = path.isEmpty ? "" : path + "/"
            var folders = Set<RemotePath>()
            var entries: [RemoteEntry] = []
            for (filePath, file) in state.files where filePath.hasPrefix(prefix) {
                let rest = filePath.dropFirst(prefix.count)
                if let slash = rest.firstIndex(of: "/") {
                    folders.insert(prefix + rest[..<slash])
                } else {
                    entries.append(RemoteEntry(path: filePath, size: Int64(file.data.count), modified: file.modified))
                }
            }
            return entries + folders.map { RemoteEntry(path: $0, isDirectory: true, size: 0, modified: .distantPast) }
        }
    }

    func stopDownloads() async {
        record("\(name) stop")
    }

    func download(_ entry: RemoteEntry, to local: URL) async throws {
        let path = entry.path
        record("\(name) download \(path)")
        let data = try state.withLock { state in
            state.downloads.append(path)
            if let error = state.downloadErrors[path]?.first {
                state.downloadErrors[path]?.removeFirst()
                throw error
            }
            guard let file = state.files[path] else { throw URLError(.fileDoesNotExist) }
            return state.shortened.contains(path) ? file.data.dropLast() : file.data
        }
        try data.write(to: local)
    }

    func read(_ entry: RemoteEntry, range: Range<Int64>) async throws -> Data {
        record("\(name) read \(entry.path)")
        let (file, error) = state.withLock { ($0.files[entry.path], $0.readError) }
        if let error { throw error }
        guard let file else { throw URLError(.fileDoesNotExist) }
        return file.data.subdata(in: Int(range.lowerBound)..<Int(range.upperBound))
    }
}
