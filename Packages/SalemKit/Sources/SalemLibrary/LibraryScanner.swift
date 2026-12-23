import Foundation
import GRDB
import SalemCore
import Synchronization

/// Keeps the library in step with a folder of audio files: the app's Documents, until sync exists (Phase 4).
///
/// Mirror mode: the folder is the source of truth. A new or changed file is stored (`BlobStore`) and its tags
/// read; a file that disappeared leaves the library, but only after a complete listing (plan D8: a partial
/// listing never deletes). Blobs and covers nothing refers to anymore are deleted afterwards.
/// Don't run two scans at once: the caller owns a single scan task.
///
/// Its import pipeline (`importAlone`, `previousFailure`, `sweep`) is shared with the sync from a server (SalemSync).

public struct LibraryScanner: Sendable {
    public let database: LibraryDatabase
    public let blobs: BlobStore
    public let artwork: ArtworkStore
    /// The imports running, shared by every copy of this scanner: the sweep leaves their files alone.
    private let imports = Imports()

    public init(database: LibraryDatabase, blobs: BlobStore, artwork: ArtworkStore) {
        self.database = database
        self.blobs = blobs
        self.artwork = artwork
    }

    /// Imports running and started. A file an import moved into place has no row until its transaction commits, and
    /// a track downloaded to play (plan D25) is imported beside a sync's sweep, outside the one-job-at-a-time queue.
    final class Imports: Sendable {
        private let state = Mutex((running: 0, started: 0))

        func begin() { state.withLock { $0 = ($0.running + 1, $0.started + 1) } }
        func end() { state.withLock { $0.running -= 1 } }
        /// How many started, if none is running: one running may commit its row after the sweep read them.
        var startedIfIdle: Int? { state.withLock { $0.running == 0 ? $0.started : nil } }

        /// Runs `body` if no import is running and none started since `started`, holding off any that starts.
        func ifNoneSince(_ started: Int, _ body: () -> Void) {
            state.withLock { if $0.running == 0 && $0.started == started { body() } }
        }
    }

    public struct Report: Equatable, Sendable {
        public var added = 0
        public var unchanged = 0
        public var removed = 0
        /// Files that couldn't be stored (unreadable, not valid FLAC, failed verification), this time or before.
        /// They stay out of the library and are skipped until they change, or `retryingFailures` is set; a file that
        /// stopped the app, until it changes.
        public var failures: [Failure] = []
        /// False when some folder couldn't be listed; nothing was removed then.
        public var listingComplete = true
    }

    public struct Failure: Equatable, Sendable {
        public var path: String
        public var reason: ImportError

        public init(path: String, reason: ImportError) {
            self.path = path
            self.reason = reason
        }
    }

    /// Scans `root` as the `documents` source. `@concurrent`: hashing, remuxing and decoding never run on the
    /// caller's actor (the main thread, from the app).
    ///
    /// A file that failed before is skipped until it changes, unless `retryingFailures` (pull to refresh: the cause
    /// may have passed, a full disk say). One that stopped the app is never retried unchanged.
    @concurrent
    public func scan(_ root: URL, retryingFailures: Bool = false) async throws -> Report {
        var report = Report()
        guard let sourceID = try await database.documentsSource().id else { return report }
        let (files, listingComplete) = listAudioFiles(in: root)
        report.listingComplete = listingComplete
        let known = try await database.writer.read { db in
            try SyncEntry.filter(Column("sourceID") == sourceID).fetchAll(db)
        }
        let entries = Dictionary(uniqueKeysWithValues: known.map { ($0.path, $0) })
        let previous = try await database.writer.read { db in
            try ImportAttempt.filter(Column("sourceID") == sourceID).fetchAll(db)
        }
        let attempts = Dictionary(uniqueKeysWithValues: previous.map { ($0.path, $0) })

        var batch: [File] = []
        // Files that were being imported when the app stopped: with several imports at once, any of them may be the
        // one that stopped it. Each goes again alone, after the rest, so a later stop names exactly one file.
        var suspects: [File] = []
        for file in files {
            if let entry = entries[file.path], entry.size == file.size, entry.modified == file.modified {
                report.unchanged += 1
                continue
            }
            guard let attempt = attempts[file.path], attempt.size == file.size, attempt.modified == file.modified
            else {
                batch.append(file)
                continue
            }
            switch attempt.reason {
            case nil, Self.importingAlone?: suspects.append(file)
            case Self.importingAgain?:
                if retryingFailures {
                    suspects.append(file)
                } else {
                    report.failures.append(Failure(path: file.path, reason: .stoppedTheApp))
                }
            case let reason? where !retryingFailures:
                report.failures.append(Failure(path: file.path, reason: ImportError(saved: reason)))
            default: batch.append(file)
            }
        }

        try await withThrowingTaskGroup(of: Failure?.self) { group in
            var pending = batch.makeIterator()
            for _ in 0..<Self.parallelImports {
                if let file = pending.next() { group.addTask { try await importFile(file, sourceID: sourceID) } }
            }
            while let failure = try await group.next() {
                if let failure { report.failures.append(failure) } else { report.added += 1 }
                if let file = pending.next() { group.addTask { try await importFile(file, sourceID: sourceID) } }
            }
        }
        for file in suspects {
            let marker = Self.marker(after: attempts[file.path]?.reason)
            if let failure = try await importFile(file, sourceID: sourceID, marker: marker) {
                report.failures.append(failure)
            } else {
                report.added += 1
            }
        }
        report.failures.sort { $0.path < $1.path }  // imports finish in any order

        if listingComplete {
            let present = Set(files.map(\.path))
            let gone = entries.keys.filter { !present.contains($0) }
            report.removed = gone.count
            let goneAttempts = attempts.keys.filter { !present.contains($0) }
            try await database.removeEntries(Array(Set(gone + goneAttempts)), of: sourceID)
        }
        try await sweep()
        return report
    }

    /// Imports at once. Each one hashes, remuxes and decodes on its own core; a phone has six, and the UI and the
    /// music playing need theirs.
    static let parallelImports = 3

    /// The `reason` of a file imported alone (see `suspects`). Left behind, the app stopped during its import: once,
    /// which may not be the file's fault (iOS ends apps in the background, the user closes it), so it's tried again.
    static let importingAlone = "importing alone"
    /// The same, a second time in a row: the file stops the app, and is skipped until it changes or a retry is asked.
    static let importingAgain = "importing again"

    /// The mark for importing a file alone after `previous`, its attempt's reason.
    static func marker(after previous: String?) -> String {
        previous == importingAlone || previous == importingAgain ? importingAgain : importingAlone
    }

    /// Imports `file` with nothing else importing (a sync: one file at a time). Nil when it was added; its failure
    /// otherwise, remembered so `previousFailure` skips it until it changes. Throws only when the database does.
    public func importAlone(_ file: File, sourceID: Int64) async throws -> Failure? {
        let previous = try await attempt(of: file, sourceID: sourceID)
        return try await importFile(file, sourceID: sourceID, marker: Self.marker(after: previous?.reason))
    }

    /// Files opened in Salem only to play them (plan D33): imported into the hidden `opened` source in place of those
    /// opened before, whose blobs go at the next sweep unless the library has them too. Each one's path there is its
    /// name, numbered when two share it. Returns the source, the paths imported in order, and the failures.
    /// `@concurrent`, as `scan`.
    @concurrent
    public func open(
        _ urls: [URL], sourceName: String
    ) async throws -> (sourceID: SourceID, paths: [String], failures: [Failure]) {
        let sourceID = try await database.openedSource(named: sourceName).id!
        try await database.removeEntries(try await database.syncEntries(of: sourceID).map(\.path), of: sourceID)
        var (paths, failures, names) = ([String](), [Failure](), Set<String>())
        for url in urls {
            var path = url.lastPathComponent
            var number = 1
            while !names.insert(path).inserted {
                number += 1
                path = "\(url.deletingPathExtension().lastPathComponent) \(number).\(url.pathExtension)"
            }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]),
                let size = values.fileSize, let modified = values.contentModificationDate
            else {
                failures.append(Failure(path: path, reason: .damaged))
                continue
            }
            let file = File(url: url, path: path, size: Int64(size), modified: modified)
            if let failure = try await importAlone(file, sourceID: sourceID) {
                failures.append(failure)
            } else {
                paths.append(path)
            }
        }
        return (sourceID, paths, failures)
    }

    /// Enters `file`, still on its server, in the library without its audio (plan D25): a provisional track, its tags
    /// and cover read from ranges of the file through `read`. Its first download promotes it to its SHA-256 (`point`).
    /// Nil when it was added; its failure otherwise, skipped until it changes as `importAlone`'s. A wrong password or
    /// no connection (`RemoteSourceError`) is thrown instead: it's no fault of the file.
    public func importTags(
        of file: File, sourceID: Int64, read: @escaping @Sendable (Range<Int64>) async throws -> Data
    ) async throws -> Failure? {
        let previous = try await attempt(of: file, sourceID: sourceID)
        return try await importFile(file, sourceID: sourceID, marker: Self.marker(after: previous?.reason)) {
            try await addTags(file, sourceID: sourceID) { range in
                do {
                    return try await read(range)
                } catch let error where !(error is RemoteSourceError || error is CancellationError) {
                    throw ImportError.server
                }
            }
        }
    }

    /// Why `file` isn't worth importing again, if it failed before with the same size and date: its reason, or that
    /// it stopped the app twice. Nil to import it, and always with `retryingFailures` (the user asked).
    public func previousFailure(of file: File, sourceID: Int64, retryingFailures: Bool) async throws -> Failure? {
        guard let attempt = try await attempt(of: file, sourceID: sourceID), !retryingFailures else { return nil }
        switch attempt.reason {
        case nil, Self.importingAlone?: return nil  // stopped the app once: once more
        case Self.importingAgain?: return Failure(path: file.path, reason: .stoppedTheApp)
        case let reason?: return Failure(path: file.path, reason: ImportError(saved: reason))
        }
    }

    /// `file`'s attempt, if it's of this version: same size and date, and same ETag when both have one (as the sync
    /// planner tells versions apart).
    private func attempt(of file: File, sourceID: Int64) async throws -> ImportAttempt? {
        let attempt = try await database.writer.read { db in
            try ImportAttempt.filter(Column("sourceID") == sourceID && Column("path") == file.path).fetchOne(db)
        }
        guard let attempt, attempt.size == file.size, attempt.modified == file.modified,
            attempt.etag == nil || file.etag == nil || attempt.etag == file.etag
        else { return nil }
        return attempt
    }

    /// The files of a source that failed to import, and why, by path: skipped until they change. Ask between jobs:
    /// during one, a file being imported alone would read as one that stopped the app.
    public func skippedFiles(of sourceID: Int64) async throws -> [Failure] {
        try await database.writer.read { db in
            try ImportAttempt.filter(Column("sourceID") == sourceID).order(Column("path")).fetchAll(db)
                .compactMap { attempt in
                    switch attempt.reason {
                    // The app stopped during its import once, maybe with others: the next job tries it again alone.
                    case nil, Self.importingAlone?: nil
                    case Self.importingAgain?: Failure(path: attempt.path, reason: .stoppedTheApp)
                    case let reason?: Failure(path: attempt.path, reason: ImportError(saved: reason))
                    }
                }
        }
    }

    /// Imports `file` (with `adding` in place of `add`), marking it in `importAttempt` meanwhile (`marker` as the
    /// reason). Nil when it was added; its failure otherwise, remembered so it's skipped until it changes. Throws when
    /// the database does, and a server's `RemoteSourceError` or a cancellation, which aren't the file's.
    private func importFile(
        _ file: File, sourceID: Int64, marker: String? = nil, adding: (() async throws -> Void)? = nil
    ) async throws -> Failure? {
        let attempt = ImportAttempt(
            sourceID: sourceID, path: file.path, size: file.size, modified: file.modified, reason: marker,
            etag: file.etag)
        try await database.writer.write { try attempt.save($0) }
        imports.begin()
        defer { imports.end() }
        do {
            if let adding { try await adding() } else { try await add(file, sourceID: sourceID) }
            try await database.writer.write { _ = try attempt.delete($0) }
            return nil
        } catch let error where error is RemoteSourceError || error is CancellationError {
            try await database.writer.write { _ = try attempt.delete($0) }
            throw error
        } catch {
            let reason = ImportError(error)
            var failed = attempt
            failed.reason = reason.saved
            try await database.writer.write { [failed] in try failed.save($0) }
            return Failure(path: file.path, reason: reason)
        }
    }

    /// A file being imported, or one that failed (see the `importAttempt` table).
    struct ImportAttempt: Codable, Equatable, FetchableRecord, PersistableRecord {
        var sourceID: Int64
        var path: String
        var size: Int64
        var modified: Date
        /// Why it failed (`ImportError.saved`); nil while it's being imported (`importingAlone` when alone), or if the
        /// app stopped then.
        var reason: String?
        /// The server's ETag for this version; nil for Documents, and for attempts before the v3 migration.
        var etag: String? = nil

        static func databaseDateEncodingStrategy(for column: String) -> DatabaseDateEncodingStrategy {
            .timeIntervalSinceReferenceDate
        }

        static func databaseDateDecodingStrategy(for column: String) -> DatabaseDateDecodingStrategy {
            .timeIntervalSinceReferenceDate
        }
    }

    /// One file to import: where it is now, and the path, size and date (and ETag) it has in its source.
    public struct File: Sendable {
        /// Nil for a file left on its server, whose tags are read from it (`importTags`).
        public var url: URL?
        public var path: String
        public var size: Int64
        public var modified: Date
        public var etag: String?

        public init(url: URL?, path: String, size: Int64, modified: Date, etag: String? = nil) {
            self.url = url
            self.path = path
            self.size = size
            self.modified = modified
            self.etag = etag
        }
    }

    /// The folder at the root of Documents where iOS leaves files opened in Salem: never part of the library.
    public static let inbox = "Inbox"

    /// Every audio file (`audioFileExtensions`) under `root` but `inbox`, sorted by path, and whether the whole tree
    /// could be listed.
    func listAudioFiles(in root: URL) -> (files: [File], complete: Bool) {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        var complete = true
        guard
            let enumerator = FileManager.default.enumerator(
                at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles, .skipsPackageDescendants],
                errorHandler: { _, _ in
                    complete = false
                    return true
                })
        else { return ([], false) }

        // Resolve /var → /private/var and the like, so paths relative to the root are stable.
        let rootPath = root.resolvingSymlinksInPath().path + "/"
        var files: [File] = []
        for case let url as URL in enumerator {
            // Where iOS leaves a file opened in Salem from another app, until the app moves it to `Received`.
            if enumerator.level == 1 && url.lastPathComponent == Self.inbox {
                enumerator.skipDescendants()
                continue
            }
            guard audioFileExtensions.contains(url.pathExtension.lowercased()) else { continue }
            // Unreadable attributes make the listing incomplete: the file is there, so it must not count as gone.
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else {
                complete = false
                continue
            }
            // Not a regular file (a symbolic link, say): not ours to import.
            guard values.isRegularFile == true, let size = values.fileSize,
                let modified = values.contentModificationDate
            else { continue }
            let path = String(url.resolvingSymlinksInPath().path.dropFirst(rootPath.count))
            files.append(File(url: url, path: path, size: Int64(size), modified: modified))
        }
        return (files.sorted { $0.path < $1.path }, complete)
    }

    /// Points `file.path` at its blob, storing the blob first unless the same content is already there.
    private func add(_ file: File, sourceID: Int64) async throws {
        guard let url = file.url else { throw CocoaError(.fileNoSuchFile) }
        let id = try BlobStore.sha256(of: url)
        let entry = SyncEntry(
            sourceID: sourceID, path: file.path, size: file.size, modified: file.modified, etag: file.etag, blobID: id)
        let isStored = try await database.writer.read {
            try Blob.filter(id: id).filter(Column("stored") == true).fetchCount($0) > 0
        }
        if isStored {
            try await database.writer.write { try Self.point(entry, $0) }
            return
        }
        let (blob, metadata) = try await blobs.store(url, id: id)
        let artworkID = try metadata.cover.flatMap(artwork.store)
        let track = Track(blobID: id, metadata: metadata, artworkID: artworkID)
        try await database.writer.write { db in
            // The same content at another path may have been imported meanwhile (imports run in parallel), or it was
            // evicted from the cache and kept its row, track and plays (plan D25).
            if try Blob.exists(db, id: id) {
                try db.execute(sql: "UPDATE blob SET stored = 1 WHERE id = ?", arguments: [id])
            } else {
                try blob.insert(db)
                try track.insert(db)
            }
            try Self.point(entry, db)
        }
    }

    /// Points `file.path` at a provisional track (plan D25), its tags and cover read through `read`. A path read before
    /// (its file changed since) gets its track again; one that was stored hands it its history (plays, playlists,
    /// queues) and drops its blob, to the next sweep.
    private func addTags(
        _ file: File, sourceID: Int64, read: (Range<Int64>) async throws -> Data
    ) async throws {
        let fileExtension = (file.path as NSString).pathExtension.lowercased()
        let metadata = try await TrackMetadata.reading(fileExtension: fileExtension, size: file.size, read)
        let artworkID = try metadata.cover.flatMap(artwork.store)
        let id = Blob.provisionalID(sourceID: sourceID, path: file.path)
        let entry = SyncEntry(
            sourceID: sourceID, path: file.path, size: file.size, modified: file.modified, etag: file.etag, blobID: id)
        try await database.writer.write { db in
            let previous = try SyncEntry.fetchOne(db, key: ["sourceID": sourceID, "path": file.path])?.blobID
            let previousArtwork =
                previous == id
                ? try String.fetchOne(db, sql: "SELECT artworkID FROM track WHERE blobID = ?", arguments: [id])
                : nil
            try Blob(id: id, size: file.size, fileExtension: fileExtension, stored: false).save(db)
            try Track(blobID: id, metadata: metadata, artworkID: artworkID).save(db)
            try entry.save(db)
            if let previous { try LibraryDatabase.carry(from: previous, to: entry, db) }
            if previous == id, previousArtwork != artworkID {
                try LibraryDatabase.refreshArtworkIDs(holding: id, db)
            }
        }
    }

    /// Saves `entry`. A path whose track was provisional (plan D25), or whose file changed (a retag, plan D8), hands
    /// what refers to it to the stored one. A path new here may be in a custom playlist from another device already,
    /// under the provisional ID it'd get (plan D31).
    static func point(_ entry: SyncEntry, _ db: Database) throws {
        let previous = try SyncEntry.fetchOne(db, key: ["sourceID": entry.sourceID, "path": entry.path])?.blobID
        try entry.save(db)
        if let previous, previous != entry.blobID, Blob.isProvisional(previous) {
            try LibraryDatabase.promote(previous, to: entry.blobID, db)
        } else if let previous {
            try LibraryDatabase.carry(from: previous, to: entry, db)
        } else {
            let provisional = Blob.provisionalID(sourceID: entry.sourceID, path: entry.path)
            if provisional != entry.blobID {
                try LibraryDatabase.rename(provisional, to: entry.blobID, inCustomPlaylists: db)
            }
        }
    }

    /// Deletes blobs no path points to, then the files on disk that no stored blob or track refers to: those blobs'
    /// files, the cache's evicted ones (plan D25), covers no track uses, and leftovers from a crash between a file move
    /// and its database commit (plan D8). The files
    /// wait for the next sweep if an import ran as the rows were read, or started since: its file may be in place
    /// before its row. With `deletingBlobs` false, only files go: a sync running may point a path at a blob again.
    public func sweep(deletingBlobs: Bool = true) async throws {
        let started = imports.startedIfIdle
        let (blobFiles, artworkFiles) = try await database.writer.write { db in
            if deletingBlobs { _ = try Blob.filter(sql: "id NOT IN (SELECT blobID FROM syncEntry)").deleteAll(db) }
            let blobFiles = Set(
                try Blob.filter(Column("stored") == true).fetchAll(db).map { "\($0.id).\($0.fileExtension)" })
            let artworkIDs = Set(
                try String.fetchAll(db, sql: "SELECT DISTINCT artworkID FROM track WHERE artworkID IS NOT NULL"))
            // Before their files go: a shuffled playlist's tile would show a gap for a cover gone.
            try LibraryDatabase.refreshArtworkIDs(notIn: artworkIDs, db)
            return (blobFiles, Set(artworkIDs.flatMap(ArtworkStore.fileNames)))
        }
        guard let started else { return }
        imports.ifNoneSince(started) {
            for (directory, keep) in [(blobs.directory, blobFiles), (artwork.directory, artworkFiles)] {
                let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
                for name in names where !keep.contains(name) {
                    try? FileManager.default.removeItem(at: directory.appending(path: name))
                }
            }
        }
    }
}

/// Why a file couldn't be added: a value, worded by the app (plan D28). Saved with the file's attempt, so it's skipped
/// until it changes.
public enum ImportError: Error, Equatable, Sendable {
    /// Not what its extension says, or cut short.
    case damaged
    /// An encoding Salem doesn't play: ADPCM in a WAV, a compressed AIFF-C.
    case notSupported
    /// A FLAC whose remux wouldn't decode to the same audio (plan D2).
    case changesAudio
    /// It stopped the app twice while being imported.
    case stoppedTheApp
    /// Its server couldn't send it, for a reason other than a wrong password or no connection.
    case server
    /// Any other error, in the system's words when it happened (a full disk); also a reason saved as text, before
    /// these values.
    case other(String)

    public init(_ error: any Error) {
        self =
            switch error {
            case let error as ImportError: error
            case FLACError.audioMismatch: .changesAudio
            case is FLACError, CocoaError.fileReadCorruptFile: .damaged
            case CocoaError.fileReadUnsupportedScheme: .notSupported
            default: .other(error.localizedDescription)
            }
    }

    /// As `importAttempt.reason` keeps it. `stoppedTheApp` has its own marks (`LibraryScanner.importingAgain`).
    var saved: String {
        switch self {
        case .damaged: "damaged"
        case .notSupported: "notSupported"
        case .changesAudio: "changesAudio"
        case .stoppedTheApp: LibraryScanner.importingAgain
        case .server: "server"
        case .other(let words): words
        }
    }

    init(saved: String) {
        self = [Self.damaged, .notSupported, .changesAudio, .server].first { $0.saved == saved } ?? .other(saved)
    }
}
