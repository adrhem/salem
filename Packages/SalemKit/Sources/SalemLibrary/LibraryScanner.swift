import Foundation
import GRDB

/// Keeps the library in step with a folder of audio files: the app's Documents, until sync exists (Phase 4).
///
/// Mirror mode: the folder is the source of truth. A new or changed file is stored (`BlobStore`) and its tags
/// read; a file that disappeared leaves the library, but only after a complete listing (plan D8: a partial
/// listing never deletes). Blobs and covers nothing refers to anymore are deleted afterwards.
/// Don't run two scans at once: the caller owns a single scan task.
public struct LibraryScanner: Sendable {
    public let database: LibraryDatabase
    public let blobs: BlobStore
    public let artwork: ArtworkStore

    public init(database: LibraryDatabase, blobs: BlobStore, artwork: ArtworkStore) {
        self.database = database
        self.blobs = blobs
        self.artwork = artwork
    }

    public struct Report: Equatable, Sendable {
        public var added = 0
        public var unchanged = 0
        public var removed = 0
        /// Files that couldn't be stored (unreadable, not valid FLAC, failed verification), this time or before.
        /// They stay out of the library and are skipped until they change, or `retryingFailures` is set.
        public var failures: [Failure] = []
        /// False when some folder couldn't be listed; nothing was removed then.
        public var listingComplete = true
    }

    public struct Failure: Equatable, Sendable {
        public var path: String
        public var reason: String
    }

    /// Scans `root` as the `documents` source. `@concurrent`: hashing, remuxing and decoding never run on the
    /// caller's actor (the main thread, from the app).
    ///
    /// A file that failed before is skipped until it changes, unless `retryingFailures` (pull to refresh: the cause
    /// may have passed, a full disk say). One that stopped the app is never retried unchanged.
    @concurrent
    public func scan(_ root: URL, retryingFailures: Bool = false) async throws -> Report {
        var report = Report()
        let sourceID = try await documentsSourceID()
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

        // ponytail: one file at a time. Upgrade path: a few files in parallel (TaskGroup).
        for file in files {
            if let entry = entries[file.path], entry.size == file.size, entry.modified == file.modified {
                report.unchanged += 1
                continue
            }
            if let attempt = attempts[file.path], attempt.size == file.size, attempt.modified == file.modified,
                attempt.reason == nil || !retryingFailures
            {
                report.failures.append(Failure(path: file.path, reason: attempt.reason ?? Self.crashedReason))
                continue
            }
            let attempt = ImportAttempt(sourceID: sourceID, path: file.path, size: file.size, modified: file.modified)
            try await database.writer.write { try attempt.save($0) }
            do {
                try await add(file, sourceID: sourceID)
                report.added += 1
                try await database.writer.write { _ = try attempt.delete($0) }
            } catch {
                var failed = attempt
                failed.reason = String(describing: error)
                report.failures.append(Failure(path: file.path, reason: failed.reason ?? ""))
                try await database.writer.write { [failed] in try failed.save($0) }
            }
        }

        if listingComplete {
            let present = Set(files.map(\.path))
            let gone = entries.keys.filter { !present.contains($0) }
            report.removed = gone.count
            let goneAttempts = attempts.keys.filter { !present.contains($0) }
            try await database.writer.write { db in
                _ = try SyncEntry.filter(Column("sourceID") == sourceID && gone.contains(Column("path"))).deleteAll(db)
                _ = try ImportAttempt.filter(Column("sourceID") == sourceID && goneAttempts.contains(Column("path")))
                    .deleteAll(db)
            }
        }
        try await sweep()
        return report
    }

    static let crashedReason = "The app stopped while importing this file; it's skipped until the file changes."

    /// A file being imported, or one that failed (see the `importAttempt` table).
    struct ImportAttempt: Codable, Equatable, FetchableRecord, PersistableRecord {
        var sourceID: Int64
        var path: String
        var size: Int64
        var modified: Date
        /// Why it failed; nil while it's being imported, or if the app stopped on it.
        var reason: String?

        static func databaseDateEncodingStrategy(for column: String) -> DatabaseDateEncodingStrategy {
            .timeIntervalSinceReferenceDate
        }

        static func databaseDateDecodingStrategy(for column: String) -> DatabaseDateDecodingStrategy {
            .timeIntervalSinceReferenceDate
        }
    }

    /// One file found on disk, with its path relative to the scanned root.
    struct File {
        var url: URL
        var path: String
        var size: Int64
        var modified: Date
    }

    /// Every `.flac` and `.m4a` under `root`, sorted by path, and whether the whole tree could be listed.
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
        for case let url as URL in enumerator where ["flac", "m4a"].contains(url.pathExtension.lowercased()) {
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
        let id = try BlobStore.sha256(of: file.url)
        let entry = SyncEntry(
            sourceID: sourceID, path: file.path, size: file.size, modified: file.modified, blobID: id)
        if try await database.writer.read({ try Blob.exists($0, id: id) }) {
            try await database.writer.write { try entry.save($0) }
            return
        }
        let (blob, metadata) = try await blobs.store(file.url, id: id)
        let artworkID = try metadata.cover.flatMap(artwork.store)
        let track = Track(blobID: id, metadata: metadata, artworkID: artworkID)
        try await database.writer.write { db in
            try blob.insert(db)
            try track.insert(db)
            try entry.save(db)
        }
    }

    /// Deletes blobs no path points to, then the files on disk that no row refers to: those blobs' files, covers
    /// no track uses, and leftovers from a crash between a file move and its database commit (plan D8).
    private func sweep() async throws {
        let (blobFiles, artworkFiles) = try await database.writer.write { db in
            _ = try Blob.filter(sql: "id NOT IN (SELECT blobID FROM syncEntry)").deleteAll(db)
            let blobFiles = Set(try Blob.fetchAll(db).map { "\($0.id).\($0.fileExtension)" })
            let artworkFiles = Set(
                try String.fetchAll(db, sql: "SELECT DISTINCT artworkID FROM track WHERE artworkID IS NOT NULL")
                    .flatMap(ArtworkStore.fileNames))
            return (blobFiles, artworkFiles)
        }
        for (directory, keep) in [(blobs.directory, blobFiles), (artwork.directory, artworkFiles)] {
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
            for name in names where !keep.contains(name) {
                try? FileManager.default.removeItem(at: directory.appending(path: name))
            }
        }
    }

    /// The `documents` source's row, created on first use.
    private func documentsSourceID() async throws -> Int64 {
        try await database.writer.write { db in
            if let id = try Source.filter(Column("kind") == Source.Kind.documents.rawValue).fetchOne(db)?.id {
                return id
            }
            var source = Source(kind: .documents, name: "Documents")
            try source.insert(db)
            return source.id!
        }
    }
}
