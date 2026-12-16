import Foundation
import OSLog
import Observation
import SalemCore
import SalemLibrary

/// Keeps the library in step with every source (plan D8): scans Documents and syncs each server, one job at a time,
/// and tells the UI what each source is doing and how its last job went.
///
/// One at a time because each job ends with a sweep that deletes blob files no row points to, and another job's file
/// sits in the blob folder for a moment before its row is written.
@MainActor @Observable
public final class SyncCenter {
    public enum State: Equatable, Sendable {
        /// Queued behind another source's job.
        case waiting
        /// Running: a server's progress once its downloads are planned.
        case syncing(SyncRunner.Progress?)
    }

    /// How a source's last job ended, this launch.
    public enum Outcome: Equatable, Sendable {
        /// It ran: what changed, what failed, and why it stopped early, if it did.
        case finished(SyncRunner.Report)
        /// It couldn't run: the library's database failed.
        case failed(String)
    }

    /// What each source is doing; a source that's idle isn't in it.
    public private(set) var states: [SourceID: State] = [:]
    public private(set) var outcomes: [SourceID: Outcome] = [:]
    /// The files the syncs running still have to download: the badge on Downloads. A server waiting its turn, or still
    /// listing, adds its files once its downloads are planned.
    public var pendingDownloads: Int {
        states.values.reduce(0) { sum, state in
            guard case .syncing(let progress?) = state else { return sum }
            return sum + progress.filesLeft
        }
    }
    /// The only connection is cellular data or a hotspot: with `wifiOnly`, servers wait for Wi-Fi.
    public private(set) var isOnlyExpensiveNetwork = false {
        didSet { if isOnlyExpensiveNetwork != oldValue { onAvailabilityChanged?() } }
    }
    /// No connection at all.
    public private(set) var isOffline = false { didSet { if isOffline != oldValue { onAvailabilityChanged?() } } }
    /// Servers a download to play couldn't reach (plan D25), or a sync: until the network changes or a sync reaches
    /// them, their tracks not on this device are out of reach.
    public private(set) var unreachable: Set<SourceID> = [] {
        didSet { if unreachable != oldValue { onAvailabilityChanged?() } }
    }
    /// Servers the user paused: nothing syncs them until they're resumed.
    public private(set) var paused: Set<SourceID>

    public let library: LibraryScanner
    /// Whether downloads keep off cellular data and hotspots: then a connection that's only those doesn't retry, and
    /// tracks not on this device are out of reach. The app's setting: set it as it changes.
    public var wifiOnly = true { didSet { if wifiOnly != oldValue { onAvailabilityChanged?() } } }
    /// The bytes the cache of tracks played on demand may take (plan D25): past it, tracks are evicted. The app's
    /// setting: set it as it changes.
    public var cacheLimit: Int64 = 10_000_000_000 {
        didSet { if cacheLimit < oldValue { Task { await trimCache() } } }
    }
    /// The bytes the cache takes now, as of its last trim.
    public private(set) var cacheUsed: Int64 = 0
    /// The tracks the cache must keep: the one playing and the next two.
    @ObservationIgnored public var keepInCache: () -> Set<TrackID> = { [] }
    /// The bytes free on the device, for what it may use now (iOS frees purgeable space for it); nil if unknown.
    @ObservationIgnored var freeSpace: () -> Int64? = {
        try? URL.documentsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
    }
    /// Whenever tracks not on this device come in or out of reach (`downloadBlocked`): the player chooses again what
    /// plays next.
    @ObservationIgnored public var onAvailabilityChanged: (() -> Void)?
    /// Each time `paused` changes, so the app can keep it for the next launch.
    @ObservationIgnored public var onPausedChanged: (Set<SourceID>) -> Void = { _ in }
    /// After a job that added or removed files: views reload, the queue playing follows.
    @ObservationIgnored public var onLibraryChanged: (() async -> Void)?
    /// Called as each job starts, with what cancels it; what it returns, as it ends. The app asks for background time
    /// with it, so a job started in the foreground can finish, and cancels the job when that time runs out: it stops
    /// between two files, so no import is left halfway to look like it stopped the app.
    @ObservationIgnored public var keepAlive: (_ cancel: @escaping () -> Void) -> (() -> Void) = { _ in {} }
    @ObservationIgnored var now: () -> Date = Date.init
    /// The server behind a source for a track played on demand (plan D25); nil, `makeRemote`'s. The app's downloads
    /// these in the foreground: a background session waits for a server out of reach, and the music can't.
    @ObservationIgnored public var makePlayingRemote: ((Source) throws -> any RemoteSource)?

    @ObservationIgnored private let documents: URL
    @ObservationIgnored private let makeRemote: (Source) throws -> any RemoteSource
    @ObservationIgnored private var lane: Task<Void, Never>?
    /// Each source's job, queued or running, with a token to tell it from a later one.
    @ObservationIgnored private var jobs: [SourceID: (token: UUID, task: Task<Void, Never>)] = [:]
    /// Tracks downloading to play, by the ID they were asked by.
    @ObservationIgnored private var fetches: [TrackID: Task<TrackID, any Error>] = [:]
    @ObservationIgnored private var trim: Task<Void, Never>?
    @ObservationIgnored private let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Salem", category: "sync")

    /// - Parameters:
    ///   - documents: the folder the Documents source scans.
    ///   - makeRemote: the server behind a source, signed in; throws `RemoteSourceError.unauthorized` without a
    ///     password.
    ///   - paused: the servers paused when the app last ran.
    public init(
        library: LibraryScanner, documents: URL, paused: Set<SourceID> = [],
        makeRemote: @escaping (Source) throws -> any RemoteSource
    ) {
        self.library = library
        self.documents = documents
        self.paused = paused
        self.makeRemote = makeRemote
    }

    /// Syncs `source` (scans it, for Documents) after the jobs queued before it, and returns once it's done. If it's
    /// already queued or running, waits for that job instead; with `retryingFailures`, then runs once more, retrying
    /// files that failed before (the user asked). Not while it's paused.
    public func sync(_ source: Source, retryingFailures: Bool = false) async {
        guard let id = source.id, !paused.contains(id) else { return }
        if let job = jobs[id] {
            await job.task.value
            guard retryingFailures else { return }
            if let next = jobs[id] { return await next.task.value }  // someone else queued it again meanwhile
        }
        states[id] = .waiting
        let previous = lane
        let token = UUID()
        let task = Task {
            await previous?.value
            // Paused or removed while queued.
            if !Task.isCancelled && !paused.contains(id) { await run(id, retryingFailures: retryingFailures) }
            if jobs[id]?.token == token { (states[id], jobs[id]) = (nil, nil) }
        }
        jobs[id] = (token, task)
        lane = task
        await task.value
    }

    /// Scans Documents and syncs every server last synced more than `interval` ago, or every one when nil.
    public func syncAll(olderThan interval: TimeInterval? = nil) async {
        do {
            _ = try await library.database.documentsSource()  // the first launch has none yet
            for source in try await library.database.sources() where isDue(source, interval) {
                Task { await sync(source) }
            }
        } catch {
            log.error("Couldn't read the sources: \(error)")
        }
    }

    /// The network changed: servers stopped for lack of a connection sync again once there's one they may use, and
    /// any server may be in reach again (another Wi-Fi network, say).
    public func networkChanged(available: Bool, expensive: Bool) {
        isOnlyExpensiveNetwork = available && expensive
        isOffline = !available
        unreachable = []
        guard available, !(expensive && wifiOnly) else { return }
        let unreachable = outcomes.compactMap { id, outcome in
            if case .finished(let report) = outcome, report.stopped == .unreachable { id } else { nil }
        }
        for id in unreachable {
            Task {
                if let source = try? await library.database.source(id) { await sync(source) }
            }
        }
    }

    /// Stops syncing `source` until it's resumed: its job is cancelled, between two files, and its downloads stop.
    /// What's stored stays; resuming downloads what's left, a file cut short from its start.
    public func pause(_ source: Source) async {
        guard let id = source.id, source.kind != .documents else { return }
        paused.insert(id)
        onPausedChanged(paused)
        await stop(source)
    }

    /// Syncs `source` again, and from now on as any other.
    public func resume(_ source: Source) async {
        guard let id = source.id, paused.remove(id) != nil else { return }
        onPausedChanged(paused)
        await sync(source)
    }

    /// Deletes `source` with its music, after the jobs queued before it (its own is cancelled): the sweep that frees
    /// its blobs must not run beside another job.
    public func remove(_ source: Source) async {
        guard let id = source.id else { return }
        await stop(source)
        if paused.remove(id) != nil { onPausedChanged(paused) }
        let previous = lane
        let job = Task {
            await previous?.value
            do {
                try await library.database.remove(id)
                try await library.sweep()
            } catch {
                log.error("Couldn't remove \(source.name): \(error)")
            }
            outcomes[id] = nil
            await trimCache(reloading: false)
            await onLibraryChanged?()
        }
        lane = job
        await job.value
    }

    /// Downloads `track`, not on this device, to play it (plan D25), and returns its ID once stored: its SHA-256. Asked
    /// again meanwhile (to play it, to have it ahead), waits for the same download. Outside the queue of jobs, as a
    /// sync may take hours; the sweep leaves an import alone (`LibraryScanner`). Views reload after it.
    public func download(_ track: TrackID) async throws -> TrackID {
        let task = fetches[track] ?? Task { try await fetchNow(track) }
        fetches[track] = task
        defer { if fetches[track] == task { fetches[track] = nil } }
        return try await task.value
    }

    /// Evicts every track of the cache it can: all but the one playing and the next two (plan D25).
    public func clearCache() async {
        await trimCache(to: 0)
    }

    /// Evicts tracks until the cache fits in `limit`, else `cacheLimit` (plan D25), and leaves `LibraryScanner.keepFree` bytes free on
    /// the device, never those of `keepInCache` or `keeping`, and
    /// updates `cacheUsed`. One trim at a time, each from what the last one left. Views reload after an eviction,
    /// unless `reloading` is false: the caller reloads them anyway.
    public func trimCache(to limit: Int64? = nil, keeping: Set<TrackID> = [], reloading: Bool = true) async {
        let previous = trim
        let task = Task {
            await previous?.value
            do {
                var cached = try await library.cachedTracks()
                // By their IDs now: the player renames a track just downloaded only once its download returns.
                let keep = try keepInCache().union(keeping).map { track in
                    Blob.isProvisional(track) ? try library.database.currentID(of: track) ?? track : track
                }
                let evicted = LibraryScanner.evictions(
                    from: cached, limit: limit ?? cacheLimit, free: freeSpace() ?? .max, keeping: Set(keep))
                try await library.evict(evicted)
                cached.removeAll { Set(evicted).contains($0.id) }
                cacheUsed = cached.reduce(0) { $0 + $1.size }
                if !evicted.isEmpty {
                    log.info("Evicted \(evicted.count) tracks from the cache")
                    if reloading { await onLibraryChanged?() }
                }
            } catch {
                log.error("Couldn't trim the cache: \(error)")
            }
        }
        trim = task
        await task.value
    }

    /// Why `track`, not on this device, can't be downloaded now (plan D25): no connection, Download on Wi-Fi Only, or
    /// its server out of reach. Nil when it can.
    public func downloadBlocked(_ track: TrackID) -> OnDemandError? {
        if isOffline { return .offline }
        if isOnlyExpensiveNetwork && wifiOnly { return .wifiOnly }
        // ponytail: only a provisional ID names its server; an evicted track counts as in reach. Exact: its paths'.
        if let source = Blob.location(ofProvisional: track)?.sourceID, unreachable.contains(source) {
            return .unreachable
        }
        return nil
    }

    // MARK: Internals

    private func fetchNow(_ track: TrackID) async throws -> TrackID {
        if let blocked = downloadBlocked(track) { throw blocked }
        guard let entry = try library.database.serverEntry(of: track),
            let source = try await library.database.source(entry.sourceID)
        else { throw OnDemandError.notOnAServer }
        let runner = SyncRunner(
            remote: try (makePlayingRemote ?? makeRemote)(source), sourceID: entry.sourceID, roots: [], kept: [],
            library: library)
        do {
            let id = try await runner.fetch(entry)
            Task {
                // `id` too: the player may not have renamed its queue yet.
                await trimCache(keeping: [id], reloading: false)
                await onLibraryChanged?()
            }
            return id
        } catch RemoteSourceError.unreachable {
            unreachable.insert(entry.sourceID)
            throw RemoteSourceError.unreachable
        }
    }

    /// Cancels `source`'s job and its downloads still running in the background. The job is forgotten at once, so a
    /// sync asked right after (resuming) queues a new one instead of waiting for this one to wind down.
    private func stop(_ source: Source) async {
        guard let id = source.id else { return }
        jobs[id]?.task.cancel()
        (states[id], jobs[id]) = (nil, nil)
        guard source.kind != .documents, let remote = try? makeRemote(source) else { return }
        await remote.stopDownloads()
    }

    private func isDue(_ source: Source, _ interval: TimeInterval?) -> Bool {
        guard source.kind != .documents, let interval, let synced = source.syncedAt else { return true }
        return now().timeIntervalSince(synced) >= interval
    }

    /// Syncs the source as it is now, read again: removed while queued, there's nothing to do; edited, its new
    /// folders and address count.
    private func run(_ id: SourceID, retryingFailures: Bool) async {
        let source: Source
        do {
            guard let current = try await library.database.source(id), !Task.isCancelled else { return }
            source = current
        } catch {
            outcomes[id] = .failed(String(describing: error))
            return
        }
        states[id] = .syncing(nil)
        let end = keepAlive { [weak self] in self?.jobs[id]?.task.cancel() }
        defer { end() }
        let outcome: Outcome
        do {
            let report: SyncRunner.Report
            switch source.kind {
            case .documents:
                let scan = try await library.scan(documents, retryingFailures: retryingFailures)
                report = SyncRunner.Report(
                    added: scan.added, unchanged: scan.unchanged, removed: scan.removed, failures: scan.failures,
                    unlisted: scan.listingComplete ? [] : [""])
            case .webdav, .subsonic:
                var runner = SyncRunner(
                    remote: try makeRemote(source), sourceID: id, roots: source.folders, kept: source.keptFolders,
                    library: library)
                runner.onProgress = { [weak self] progress in
                    Task { @MainActor in
                        if case .syncing = self?.states[id] { self?.states[id] = .syncing(progress) }
                    }
                }
                report = try await runner.sync(retryingFailures: retryingFailures)
            case .opened:
                return  // nothing to sync: it holds the files last opened to play (plan D33), and `sources()` hides it
            }
            if report.stopped == nil && report.unlisted.isEmpty {
                try await library.database.markSynced(id, at: now())
            }
            outcome = .finished(report)
            if report.stopped == .unreachable { unreachable.insert(id) } else { unreachable.remove(id) }
            await trimCache(reloading: report.added + report.removed == 0)  // a folder no longer kept, say
            if report.added + report.removed > 0 { await onLibraryChanged?() }
        } catch is CancellationError {
            log.info("\(source.name): cancelled")
            return
        } catch let error as RemoteSourceError {
            outcome = .finished(SyncRunner.Report(stopped: error == .unauthorized ? .unauthorized : .unreachable))
            if error == .unreachable { unreachable.insert(id) }
        } catch {
            outcome = .failed(String(describing: error))
        }
        outcomes[id] = outcome
        log.info("\(source.name): \(String(describing: outcome))")
    }
}

/// Why a track can't be downloaded to play, besides the server's own errors.
public enum OnDemandError: Error, Equatable {
    case offline
    /// Download on Wi-Fi Only is on and the only connection is cellular data or a hotspot.
    case wifiOnly
    /// Its server is out of reach (`unreachable`).
    case unreachable
    /// No server holds it anymore.
    case notOnAServer
}
