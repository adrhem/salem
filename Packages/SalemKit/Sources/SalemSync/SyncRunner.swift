import Foundation
import SalemCore
import SalemLibrary

/// Brings one source's files in the library in line with its server (plan D8.4–D8.7): lists the selected folders,
/// plans, drops what's gone, then downloads, verifies and stores each new or changed file in its own transaction.
/// Idempotent: a sync cut short picks up where it was on the next run. Don't run two at once for the same source.
///
/// Every download starts at once, so a background session (WebDAV, plan D7) gets them all while the app runs and
/// goes on with it suspended; files are stored one at a time as they arrive.
public struct SyncRunner: Sendable {
    public let remote: any RemoteSource
    public let sourceID: Int64
    /// The folders selected on the server (plan D8.1).
    public let roots: [RemotePath]
    /// The import pipeline shared with the Documents scan: hash, deduplicate, remux and verify, store.
    public let library: LibraryScanner
    /// Bytes free for the library; nil when unknown, and then the space check is skipped.
    var freeSpace: @Sendable () -> Int64?
    /// Called after the plan and after each file is stored or fails, on no particular thread.
    public var onProgress: (@Sendable (Progress) -> Void)?
    /// Waits between attempts at a download; tests don't wait.
    var sleep: @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }

    public init(remote: any RemoteSource, sourceID: Int64, roots: [RemotePath], library: LibraryScanner) {
        self.remote = remote
        self.sourceID = sourceID
        self.roots = roots
        self.library = library
        let volume = library.blobs.directory.deletingLastPathComponent()
        freeSpace = {
            let key = URLResourceKey.volumeAvailableCapacityForImportantUsageKey
            return (try? volume.resourceValues(forKeys: [key]))?.volumeAvailableCapacityForImportantUsage
        }
    }

    public struct Report: Equatable, Sendable {
        /// Files stored this time: new paths and changed files.
        public var added = 0
        public var unchanged = 0
        public var removed = 0
        /// Files that couldn't be downloaded or stored, this time or before (skipped until they change).
        public var failures: [LibraryScanner.Failure] = []
        /// Folders that couldn't be listed: nothing gone from the server was removed then (plan D8.6).
        public var unlisted: [RemotePath] = []
        /// Why the sync stopped before the end; nil when it ran through.
        public var stopped: Stop?
    }

    /// How far the downloads are: files stored or failed, and their bytes, out of those planned.
    public struct Progress: Equatable, Sendable {
        public var files = 0
        public var totalFiles = 0
        public var bytes: Int64 = 0
        public var totalBytes: Int64 = 0

        /// 0 to 1, by bytes.
        public var fraction: Double { totalBytes > 0 ? Double(bytes) / Double(totalBytes) : 0 }
    }

    /// What stops a whole sync, instead of failing one file (plan D8.7).
    public enum Stop: Equatable, Sendable {
        /// Wrong user or password: ask for them.
        case unauthorized
        /// No way to the server: try again once there's a connection.
        case unreachable
        /// The downloads don't fit (plan D8.9), in bytes.
        case notEnoughSpace(needed: Int64, available: Int64)
    }

    /// Syncs once. Files that failed before are skipped until they change, unless `retryingFailures` (the user asked
    /// again). `@concurrent`: hashing and remuxing never run on the caller's actor.
    @concurrent
    public func sync(retryingFailures: Bool = false) async throws -> Report {
        var report = Report()
        let listing = await remote.listFiles(under: roots)
        report.unlisted = listing.failures.map(\.path)
        if let stop = listing.failures.lazy.compactMap({ Self.stop(for: $0.error) }).first {
            report.stopped = stop
            return report
        }
        let stored = try await library.database.syncEntries(of: sourceID).map {
            RemoteEntry(path: $0.path, size: $0.size, modified: $0.modified, etag: $0.etag)
        }
        let plan = SyncPlan(listing: listing, stored: stored, roots: roots)
        report.unlisted += plan.emptied
        report.unchanged = plan.unchanged
        // Entries first, blobs at the sweep: a renamed file finds its blob still there and isn't stored again.
        try await library.database.removeEntries(plan.deletions, of: sourceID)
        report.removed = plan.deletions.count

        let files = (plan.downloads + plan.redownloads).sorted { $0.path < $1.path }
        // A FLAC's remux sits next to its download until it's verified: room for the largest file twice.
        let needed = plan.bytesToDownload + (files.map(\.size).max() ?? 0)
        if !files.isEmpty, let available = freeSpace(), available < needed {
            report.stopped = .notEnoughSpace(needed: needed, available: available)
        } else {
            try await transfer(files, retryingFailures: retryingFailures, into: &report)
        }
        try await library.sweep()
        report.failures.sort { $0.path < $1.path }
        return report
    }

    /// Downloads `files` all at once and stores each as it arrives, one at a time. A wrong password or no connection
    /// stops what's left; what already arrived is still stored.
    private func transfer(_ files: [RemoteEntry], retryingFailures: Bool, into report: inout Report) async throws {
        // One folder for this sync's downloads, gone at the end: a cancelled sync leaves none behind.
        let scratch = FileManager.default.temporaryDirectory.appending(path: "sync-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        var pending: [(RemoteEntry, LibraryScanner.File)] = []
        for entry in files {
            let local = scratch.appending(
                path: "\(UUID().uuidString).\((entry.path as NSString).pathExtension.lowercased())")
            let file = LibraryScanner.File(
                url: local, path: entry.path, size: entry.size, modified: entry.modified, etag: entry.etag)
            if let failure = try await library.previousFailure(
                of: file, sourceID: sourceID, retryingFailures: retryingFailures)
            {
                report.failures.append(failure)
            } else {
                pending.append((entry, file))
            }
        }
        var progress = Progress(totalFiles: pending.count, totalBytes: pending.reduce(0) { $0 + $1.1.size })
        onProgress?(progress)
        try await withThrowingTaskGroup(of: (LibraryScanner.File, (any Error)?).self) { group in
            for (entry, file) in pending {
                group.addTask {
                    do {
                        try await download(entry, to: file.url)
                        return (file, nil)
                    } catch {
                        return (file, error)
                    }
                }
            }
            for try await (file, error) in group {
                defer {
                    try? FileManager.default.removeItem(at: file.url)
                    progress.files += 1
                    progress.bytes += file.size
                    onProgress?(progress)
                }
                switch error {
                case nil:
                    // Between files: a cancelled sync (out of background time) stops here, never halfway through one.
                    try Task.checkCancellation()
                    if let failure = try await library.importAlone(file, sourceID: sourceID) {
                        report.failures.append(failure)
                    } else {
                        report.added += 1
                    }
                case is CancellationError?: continue  // stopped, below, or the sync was cancelled
                case let error?:
                    if let stop = Self.stop(for: error) {
                        report.stopped = report.stopped ?? stop
                        group.cancelAll()
                    } else {
                        report.failures.append(.init(path: file.path, reason: error.localizedDescription))
                    }
                }
            }
        }
        try Task.checkCancellation()
    }

    /// Downloads `entry` to `local` and checks its size, in up to 3 attempts 1 and 2 seconds apart (plan D8.7). A
    /// wrong password isn't tried again.
    private func download(_ entry: RemoteEntry, to local: URL) async throws {
        for attempt in 1... {
            do {
                try await remote.download(entry, to: local)
                let size = (try FileManager.default.attributesOfItem(atPath: local.path)[.size] as? NSNumber)?
                    .int64Value
                guard size == entry.size else { throw SizeMismatch(expected: entry.size, received: size ?? 0) }
                return
            } catch {
                guard attempt < 3, error as? RemoteSourceError != .unauthorized, !(error is CancellationError) else {
                    throw error
                }
                try await sleep(.seconds(1 << (attempt - 1)))
            }
        }
    }

    private static func stop(for error: any Error) -> Stop? {
        switch error as? RemoteSourceError {
        case .unauthorized?: .unauthorized
        case .unreachable?: .unreachable
        case nil: nil
        }
    }
}

/// A download that ended with another size than the listing said: cut short, or changed meanwhile.
struct SizeMismatch: LocalizedError {
    let expected: Int64
    let received: Int64

    var errorDescription: String? { "The download was cut short or changed on the server." }
}
