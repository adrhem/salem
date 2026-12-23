import Foundation
import GRDB
import SalemCore

// SalemLibrary: GRDB database, scanner, tag readers (FLAC parser), artwork cache.

/// The library database (plan D4): which files are stored locally, where they came from, and their tags.
///
/// Every read and write goes through `writer`: a `DatabasePool` on disk in the app, an in-memory
/// `DatabaseQueue` in tests. GRDB turns on SQLite foreign keys, so the references below are enforced.
public struct LibraryDatabase: Sendable {
    public let writer: any DatabaseWriter

    /// Wraps `writer` and brings its schema up to date.
    public init(_ writer: any DatabaseWriter) throws {
        self.writer = writer
        try Self.migrator.migrate(writer)
    }

    /// The database file at `url`, created with its folder if missing. A `DatabasePool` (WAL mode): reads don't
    /// wait for writes, so the UI keeps reading while a scan writes.
    public static func open(at url: URL) throws -> LibraryDatabase {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        return try LibraryDatabase(DatabasePool(path: url.path))
    }

    /// An empty database in memory, for tests and previews.
    public static func inMemory() throws -> LibraryDatabase {
        try LibraryDatabase(DatabaseQueue())
    }

    static var migrator: DatabaseMigrator {
        var migrator = DatabaseMigrator()
        // A schema change is a new migration at the end: one already applied is never edited, so a library (and
        // what it downloaded) survives an update. In debug builds, an edited one wipes the database instead of
        // failing, which is the only way back from a mistake there.
        #if DEBUG
            migrator.eraseDatabaseOnSchemaChange = true
        #endif
        migrator.registerMigration("v1") { db in
            try db.create(table: "source") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("kind", .text).notNull()
                t.column("name", .text).notNull()
                // A server's address and user (its password is in the Keychain), and the folders chosen on it.
                t.column("url", .text)
                t.column("user", .text)
                t.column("folders", .jsonText).notNull().defaults(to: "[]")
                t.column("syncedAt", .double)
            }
            try db.create(table: "blob") { t in
                t.primaryKey("id", .text)
                t.column("size", .integer).notNull()
                t.column("fileExtension", .text).notNull()
            }
            try db.create(table: "track") { t in
                t.primaryKey("blobID", .text).references("blob", onDelete: .cascade)
                t.column("title", .text)
                t.column("artist", .text)
                t.column("albumArtist", .text)
                t.column("album", .text)
                t.column("albumKey", .text).indexed()
                t.column("discNumber", .integer)
                t.column("trackNumber", .integer)
                t.column("year", .integer)
                t.column("duration", .double).notNull()
                t.column("tags", .jsonText).notNull()
                t.column("artworkID", .text)
                t.column("format", .jsonText)
            }
            try db.create(table: "syncEntry") { t in
                t.column("sourceID", .integer).notNull().references("source", onDelete: .cascade)
                t.column("path", .text).notNull()
                t.column("size", .integer).notNull()
                t.column("modified", .double).notNull()
                t.column("etag", .text)
                // No ON DELETE: a blob that a path still points to can't be deleted (D8 reference counting).
                t.column("blobID", .text).notNull().indexed().references("blob")
                t.primaryKey(["sourceID", "path"])
            }
            // Search (plan D4): an index over track's text columns, kept in sync by triggers on track. Case and
            // accents are ignored ("corazon" finds "Corazón"); remove_diacritics 2 also handles letters with
            // several accents.
            try db.create(virtualTable: "trackFTS", using: FTS5()) { t in
                t.synchronize(withTable: "track")
                t.tokenizer = .unicode61(diacritics: .remove)
                for column in ["title", "artist", "album", "albumArtist"] { t.column(column) }
            }
            // A file being imported right now (no reason), or one that failed (its reason). The scanner skips both
            // until the file changes: a failed file isn't decoded again on every activation, and a row left without
            // a reason at launch means that file stopped the app (a crash while parsing, remuxing or decoding it),
            // so one bad file can't stop the app on every launch.
            try db.create(table: "importAttempt") { t in
                t.column("sourceID", .integer).notNull().references("source", onDelete: .cascade)
                t.column("path", .text).notNull()
                t.column("size", .integer).notNull()
                t.column("modified", .double).notNull()
                t.column("reason", .text)
                t.primaryKey(["sourceID", "path"])
            }
            // Plan D10. A playlist exists once it has been played or its rules edited: its rules, then its queue
            // (order, position) once played.
            try db.create(table: "playlist") { t in
                t.autoIncrementedPrimaryKey("id")
                t.column("source", .jsonText).notNull().unique()
                t.column("rules", .jsonText).notNull()
            }
            try db.create(table: "playlistState") { t in
                t.primaryKey("playlistID", .integer).references("playlist", onDelete: .cascade)
                t.column("queue", .jsonText).notNull()
                t.column("playedAt", .double).notNull().indexed()
            }
            // Plays per track (a blob): what "Most Played" sorts by. Gone with the blob, so a retagged file starts over.
            try db.create(table: "trackPlay") { t in
                t.primaryKey("blobID", .text).references("blob", onDelete: .cascade)
                t.column("count", .integer).notNull()
                t.column("lastPlayedAt", .double).notNull()
            }
        }
        // Plan D19: folders whose tracks don't form albums (playlists kept as folders), and their subfolders.
        migrator.registerMigration("v2") { db in
            try db.create(table: "hiddenFromAlbums") { t in
                t.column("sourceID", .integer).notNull().references("source", onDelete: .cascade)
                t.column("path", .text).notNull()
                t.primaryKey(["sourceID", "path"])
            }
        }
        // A failed import is matched by the server's ETag too, as the sync planner matches versions.
        migrator.registerMigration("v3") { db in
            try db.alter(table: "importAttempt") { t in t.add(column: "etag", .text) }
        }
        // Plan D20: the Playlists shelf shows only the playlists added to it, not everything played. Folders played
        // before it stay on it; albums leave.
        migrator.registerMigration("v4") { db in
            try db.alter(table: "playlist") { t in t.add(column: "listed", .boolean).notNull().defaults(to: false) }
            try db.execute(
                sql: """
                    UPDATE playlist SET listed = 1
                    WHERE json_extract(source, '$.folder') IS NOT NULL AND id IN (SELECT playlistID FROM playlistState)
                    """)
        }
        // Custom playlists (Phase 5): a name, and their tracks in order, each once. A track is kept by its blob ID with
        // no reference to `blob`, so one the sync removed stays in the playlist, unavailable, and is back with its file.
        migrator.registerMigration("v5") { db in
            try db.alter(table: "playlist") { t in t.add(column: "name", .text) }
            try db.create(table: "playlistTrack") { t in
                t.column("playlistID", .integer).notNull().references("playlist", onDelete: .cascade)
                t.column("position", .integer).notNull()
                t.column("blobID", .text).notNull()
                t.primaryKey(["playlistID", "position"])
                t.uniqueKey(["playlistID", "blobID"])
            }
        }
        // Each play with its date, so plays can be counted over a period ("this week"); `trackPlay` keeps the count
        // ever (D17). Plays from before are known only by each track's last one, which is copied in.
        migrator.registerMigration("v6") { db in
            try db.create(table: "play") { t in
                t.column("blobID", .text).notNull().indexed().references("blob", onDelete: .cascade)
                t.column("playedAt", .double).notNull().indexed()
            }
            try db.execute(sql: "INSERT INTO play (blobID, playedAt) SELECT blobID, lastPlayedAt FROM trackPlay")
        }
        // A blob row without its file (plan D25): a track not downloaded yet, under its provisional ID, or one evicted
        // from the cache, which keeps its row so its plays stay. Everything stored so far has its file.
        migrator.registerMigration("v7") { db in
            try db.alter(table: "blob") { t in t.add(column: "stored", .boolean).notNull().defaults(to: true) }
        }
        // Plan D25: the folders kept downloaded; the rest of a server's folders play on demand. Those chosen before
        // stay downloaded, so an update changes nothing.
        migrator.registerMigration("v8") { db in
            try db.alter(table: "source") { t in t.add(column: "keptFolders", .jsonText).notNull().defaults(to: "[]") }
            try db.execute(sql: "UPDATE source SET keptFolders = folders")
        }
        // Plan D31, sync between devices: this device's ID; an ID every device agrees on for each source; when each
        // shared record last changed and where (NULL: never edited, as a playlist only played); the deletions; the
        // shared preferences as last synced; and other devices' plays, without a foreign key to `blob`, as they may be
        // of files not here yet. What exists so far is stamped as the oldest change there can be: it's shared, but any
        // real edit wins over it, as a device can't tell a rule edited from a playlist only played before.
        migrator.registerMigration("v9") { db in
            let device = UUID().uuidString
            let oldest = 0.0  // 2001-01-01, as stamps count from
            try db.create(table: "device") { t in t.column("id", .text).notNull() }
            try db.execute(sql: "INSERT INTO device (id) VALUES (?)", arguments: [device])
            for table in ["source", "playlist", "hiddenFromAlbums"] {
                try db.alter(table: table) { t in
                    if table == "source" { t.add(column: "sharedID", .text) }
                    t.add(column: "changedAt", .double)
                    t.add(column: "changedBy", .text)
                }
                try db.execute(sql: "UPDATE \(table) SET changedAt = ?, changedBy = ?", arguments: [oldest, device])
            }
            // A playlist off the shelf with the default rules was most likely only played: no edit at all.
            for row in try Row.fetchAll(
                db, sql: "SELECT id, rules FROM playlist WHERE NOT listed AND json_extract(source, '$.custom') IS NULL")
            {
                let rules = try JSONDecoder().decode(PlaybackRules.self, from: Data((row["rules"] as String).utf8))
                if rules == PlaybackRules() {
                    try db.execute(
                        sql: "UPDATE playlist SET changedAt = NULL, changedBy = NULL WHERE id = ?",
                        arguments: [row["id"] as Int64])
                }
            }
            for id in try Int64.fetchAll(db, sql: "SELECT id FROM source") {
                try db.execute(
                    sql: "UPDATE source SET sharedID = CASE kind WHEN 'documents' THEN ? ELSE ? END WHERE id = ?",
                    arguments: [Source.documentsSharedID, UUID().uuidString, id])
            }
            try db.create(index: "source_sharedID", on: "source", columns: ["sharedID"], unique: true)
            // Each path new to the library looks itself up in custom playlists (`LibraryScanner.point`).
            try db.create(index: "playlistTrack_blobID", on: "playlistTrack", columns: ["blobID"])
            try db.create(table: "tombstone") { t in
                t.column("kind", .text).notNull()
                t.column("key", .text).notNull()
                t.column("changedAt", .double).notNull()
                t.column("changedBy", .text).notNull()
                t.primaryKey(["kind", "key"])
            }
            try db.create(table: "sharedPreference") { t in
                t.primaryKey("key", .text)
                t.column("value", .jsonText).notNull()
                t.column("changedAt", .double).notNull()
                t.column("changedBy", .text).notNull()
            }
            try db.create(table: "devicePlay") { t in
                t.column("device", .text).notNull()
                t.column("blobID", .text).notNull()
                t.column("count", .integer).notNull()
                t.column("lastPlayedAt", .double).notNull()
                t.primaryKey(["device", "blobID"])
            }
            try db.create(index: "devicePlay_blobID", on: "devicePlay", columns: ["blobID"])
            try db.create(table: "devicePlayDate") { t in
                t.column("device", .text).notNull()
                t.column("blobID", .text).notNull()
                t.column("playedAt", .double).notNull().indexed()
                t.primaryKey(["device", "blobID", "playedAt"])
            }
            // Every device's plays, this one's and the others': what Most Played and Least Played First read.
            try db.execute(
                sql: """
                    CREATE VIEW everyTrackPlay AS SELECT blobID, SUM(count) AS count, MAX(lastPlayedAt) AS lastPlayedAt
                    FROM (SELECT blobID, count, lastPlayedAt FROM trackPlay
                          UNION ALL SELECT blobID, count, lastPlayedAt FROM devicePlay)
                    GROUP BY blobID;
                    CREATE VIEW everyPlay AS SELECT blobID, playedAt FROM play
                    UNION ALL SELECT blobID, playedAt FROM devicePlayDate;
                    """)
        }
        // Keep Downloaded from the library (plan D25): a folder, an album or a custom playlist, this device's own.
        migrator.registerMigration("v10") { db in
            try db.alter(table: "playlist") { t in t.add(column: "kept", .boolean).notNull().defaults(to: false) }
        }
        // Shuffled tile covers (plan D16): cache the cycle's first four distinct cover IDs alongside `playlistState` so
        // listing shuffled playlists doesn't decode a multi-megabyte queue JSON on every shelf load.
        migrator.registerMigration("v11") { db in
            try db.alter(table: "playlistState") { t in t.add(column: "artworkIDs", .jsonText) }
        }
        return migrator
    }
}

extension LibraryDatabase {
    /// Moves what refers to the provisional track `provisional` to `id`, its SHA-256, now that its file is stored
    /// (plan D25), then drops the provisional blob with its track. Run in the transaction that points the path's
    /// `syncEntry` at `id`, after the blob and track of `id` exist.
    static func promote(_ provisional: TrackID, to id: TrackID, _ db: Database) throws {
        try carry(provisional, to: id, db)
        _ = try Blob.deleteOne(db, id: provisional)  // its track goes with it (cascade)
    }

    /// Moves what refers to track `old` to `id`, the same path's track now (plan D8): its plays, its place in custom
    /// playlists and in saved queues. A retagged file keeps its history. `id`'s blob must exist.
    static func carry(_ old: TrackID, to id: TrackID, _ db: Database) throws {
        guard old != id else { return }
        try rename(old, to: id, inCustomPlaylists: db)
        // Only the queues that hold it are decoded: json_each finds it without decoding the rest in Swift.
        let states = try PlaylistState.fetchAll(
            db,
            sql: """
                SELECT * FROM playlistState
                WHERE EXISTS (SELECT 1 FROM json_each(queue, '$.trackIDs') WHERE value = ?)
                """,
            arguments: [old])
        for var state in states {
            state.queue = state.queue.renaming(old, to: id)
            try state.update(db)
            try Self.saveArtworkIDs(of: state.queue, for: state.playlistID, db)
        }
        // Summed with `id`'s own: the same content may be at another path, played there.
        try db.execute(
            sql: """
                INSERT INTO trackPlay (blobID, count, lastPlayedAt)
                SELECT :id, count, lastPlayedAt FROM trackPlay WHERE blobID = :old  -- a WHERE, so SQLite reads ON CONFLICT as the upsert's
                ON CONFLICT (blobID) DO UPDATE SET count = count + excluded.count,
                  lastPlayedAt = max(lastPlayedAt, excluded.lastPlayedAt)
                """, arguments: ["id": id, "old": old])
        try db.execute(sql: "DELETE FROM trackPlay WHERE blobID = ?", arguments: [old])
        try db.execute(sql: "UPDATE play SET blobID = ? WHERE blobID = ?", arguments: [id, old])
    }

    /// Carries the track `entry`'s path pointed at before (`previous`) to the one it points at now, once no other path
    /// holds it (the same content stored twice stays with the other path). Run after saving `entry`.
    static func carry(from previous: TrackID, to entry: SyncEntry, _ db: Database) throws {
        guard previous != entry.blobID, try SyncEntry.filter(Column("blobID") == previous).isEmpty(db) else { return }
        try carry(previous, to: entry.blobID, db)
    }

    /// Puts `id` in place of `old` in custom playlists. A custom playlist holding both (the same content at two paths)
    /// keeps the one placed first.
    static func rename(_ old: TrackID, to id: TrackID, inCustomPlaylists db: Database) throws {
        guard
            try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM playlistTrack WHERE blobID = ?)", arguments: [old])
                == true
        else { return }
        try db.execute(
            sql: """
                DELETE FROM playlistTrack AS t WHERE t.blobID IN (:old, :new) AND EXISTS (
                    SELECT 1 FROM playlistTrack AS o WHERE o.playlistID = t.playlistID AND o.blobID IN (:old, :new)
                    AND o.blobID != t.blobID AND o.position < t.position)
                """,
            arguments: ["old": old, "new": id])
        try db.execute(
            sql: "UPDATE playlistTrack SET blobID = ? WHERE blobID = ?", arguments: [id, old])
    }

    /// Adds `source` and returns its ID.
    public func add(_ source: Source) async throws -> Int64 {
        try await writer.write { db in
            var source = source
            try source.insert(db)
            try Self.stamp("source", where: "id = ?", [source.id], db)
            return source.id!
        }
    }

    /// Saves a changed source: its name, address, user or folders. A change to what devices share is stamped (plan
    /// D31); what it keeps downloaded is this device's own.
    public func update(_ source: Source) async throws {
        try await writer.write { db in
            let before = try Source.fetchOne(db, id: source.id)
            try source.update(db)
            if before.map({
                ($0.name, $0.url, $0.user, $0.folders) != (source.name, source.url, source.user, source.folders)
            })
                ?? false
            {
                try Self.stamp("source", where: "id = ?", [source.id], db)
            }
        }
    }

    /// Deletes a source with what came from it. Its blobs no other source points to go in the next sweep
    /// (`LibraryScanner.sweep`).
    ///
    /// ponytail: its saved playlists (folder rules, queues) stay in `playlist`, unreachable: source IDs are never
    /// reused. Delete them here if the table ever grows enough to matter.
    public func remove(_ id: SourceID) async throws {
        try await writer.write { db in
            // Removed because another device did, it has its tombstone already: a new stamp would be a new change.
            if let source = try Source.fetchOne(db, id: id), source.kind != .documents,
                try !Bool.fetchOne(
                    db, sql: "SELECT EXISTS (SELECT 1 FROM tombstone WHERE kind = 'source' AND key = ?)",
                    arguments: [source.sharedID])!
            {
                try Self.bury("source", source.sharedID, db)
            }
            _ = try Source.deleteOne(db, id: id)
        }
    }

    /// How many files a source has in the library, and the bytes those on this device take (a file shared with another
    /// source counts in both).
    public func summary(of id: SourceID) async throws -> (files: Int, bytes: Int64) {
        try await writer.read { db in
            let row = try Row.fetchOne(
                db,
                sql: """
                    SELECT COUNT(*) AS files, COALESCE(SUM(CASE WHEN blob.stored THEN blob.size END), 0) AS bytes
                    FROM syncEntry JOIN blob ON blob.id = syncEntry.blobID WHERE syncEntry.sourceID = ?
                    """,
                arguments: [id])
            return (row?["files"] ?? 0, row?["bytes"] ?? 0)
        }
    }

    /// Every source: Documents first, then the servers by name. Not the files opened to play (plan D33).
    public func sources() async throws -> [Source] {
        try await writer.read {
            try Source.filter(sql: "kind != 'opened'").order(sql: "kind = 'documents' DESC, name").fetchAll($0)
        }
    }

    public func source(_ id: SourceID) async throws -> Source? {
        try await writer.read { try Source.fetchOne($0, id: id) }
    }

    /// The Documents source's row, created on first use. `name` is what the app calls it, in the user's language
    /// (plan D28): given at every launch, so a new language renames it, as its top folder shows the name.
    public func documentsSource(named name: String? = nil) async throws -> Source {
        try await writer.write { db in
            var source =
                try Source.filter(Column("kind") == Source.Kind.documents.rawValue).fetchOne(db)
                ?? Source(kind: .documents, name: "")
            if let name { source.name = name }
            try source.save(db)
            return source
        }
    }

    /// The source of the files opened in Salem only to play them (plan D33), created on first use; `name` as
    /// `documentsSource`'s, what Now Playing calls their playlist.
    public func openedSource(named name: String) async throws -> Source {
        try await writer.write { db in
            var source =
                try Source.filter(Column("kind") == Source.Kind.opened.rawValue).fetchOne(db)
                ?? Source(kind: .opened, name: name)
            source.name = name
            try source.save(db)
            return source
        }
    }

    /// Notes that `id` finished a complete sync at `date`.
    public func markSynced(_ id: SourceID, at date: Date) async throws {
        try await writer.write { db in
            try db.execute(
                sql: "UPDATE source SET syncedAt = ? WHERE id = ?",
                arguments: [date.timeIntervalSinceReferenceDate, id])
        }
    }

    /// The sources that have files in the library, by name; with `downloadedOnly`, files on this device (plan D35).
    public func sourcesWithFiles(downloadedOnly: Bool = false) async throws -> [Source] {
        try await writer.read { db in
            try Source.fetchAll(
                db,
                sql: """
                    SELECT * FROM source WHERE kind != 'opened'
                    AND EXISTS (SELECT 1 FROM syncEntry WHERE sourceID = source.id
                      AND \(Track.downloaded(downloadedOnly, in: "syncEntry")))
                    ORDER BY name
                    """
            )
        }
    }

    /// What's stored from a source: one entry per path.
    public func syncEntries(of sourceID: Int64) async throws -> [SyncEntry] {
        try await writer.read { try SyncEntry.filter(Column("sourceID") == sourceID).fetchAll($0) }
    }

    /// The paths of a source whose track has no file here: not downloaded yet, or evicted from the cache (plan D25).
    public func pathsWithoutFiles(of sourceID: Int64) async throws -> Set<String> {
        try await writer.read { db in
            Set(
                try String.fetchAll(
                    db,
                    sql: """
                        SELECT path FROM syncEntry JOIN blob ON blob.id = syncEntry.blobID
                        WHERE syncEntry.sourceID = ? AND NOT blob.stored
                        """,
                    arguments: [sourceID]))
        }
    }

    /// Drops `paths` of a source from the library, with their failed imports. A blob no other path points to goes
    /// in the next sweep (`LibraryScanner.sweep`, plan D8.5).
    public func removeEntries(_ paths: [String], of sourceID: Int64) async throws {
        guard !paths.isEmpty else { return }
        try await writer.write { db in
            _ = try SyncEntry.filter(Column("sourceID") == sourceID && paths.contains(Column("path"))).deleteAll(db)
            _ = try LibraryScanner.ImportAttempt
                .filter(Column("sourceID") == sourceID && paths.contains(Column("path"))).deleteAll(db)
        }
    }
}

/// Where files come from: the app's Documents folder (copied in by hand, before sync) or a server: WebDAV (Phase 4) or
/// Subsonic (plan D29). And the files opened in Salem only to play them (`opened`, plan D33), never shown as a source.
public struct Source: Codable, Identifiable, Equatable, Sendable, FetchableRecord, MutablePersistableRecord {
    public enum Kind: String, Codable, Sendable {
        case documents, webdav, subsonic, opened
    }

    /// SQL: the IDs of the `opened` source, for queries that leave it out.
    static let openedIDs = "(SELECT id FROM source WHERE kind = 'opened')"

    /// Nil until inserted; SQLite assigns it.
    public var id: SourceID?
    public var kind: Kind
    /// What the library calls it: a server's name, "On This iPhone" for Documents.
    public var name: String
    /// A server's address: the folder its paths are relative to (WebDAV), or the one that holds `rest/` (Subsonic). Nil
    /// for Documents.
    public var url: URL?
    /// The user a server is signed in as; the password is in the Keychain (plan D8.11).
    public var user: String?
    /// The folders chosen on a server, synced with everything under them (plan D8.1).
    public var folders: [String] { didSet { keptFolders = keptFolders.filter(folders.contains) } }
    /// Those of `folders` kept downloaded; the rest are on demand, their tracks downloaded as they play (plan D25).
    /// None for a folder just chosen.
    public var keptFolders: [String] = []
    /// When its last complete sync (or scan) ended; nil before the first.
    public var syncedAt: Date?
    /// What every device calls it (plan D31): a UUID for a server; each device's Documents is "documents", so a folder
    /// playlist's rules follow the same folder there.
    public var sharedID: String

    public static let documentsSharedID = "documents"

    public init(
        id: SourceID? = nil, kind: Kind, name: String, url: URL? = nil, user: String? = nil, folders: [String] = []
    ) {
        self.id = id
        self.kind = kind
        self.name = name
        self.url = url
        self.user = user
        self.folders = folders
        self.sharedID = kind == .documents ? Self.documentsSharedID : UUID().uuidString
    }

    public mutating func didInsert(_ inserted: InsertionSuccess) {
        id = inserted.rowID
    }

    public static func databaseDateEncodingStrategy(for column: String) -> DatabaseDateEncodingStrategy {
        .timeIntervalSinceReferenceDate
    }

    public static func databaseDateDecodingStrategy(for column: String) -> DatabaseDateDecodingStrategy {
        .timeIntervalSinceReferenceDate
    }
}

/// One unique file content, stored once as `blobs/<id>.<fileExtension>` (plan D8).
public struct Blob: Codable, Identifiable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    /// SHA-256 of the original file (the server's or the copied-in one), lowercase hex. It stays the identity
    /// when the stored file differs, e.g. a FLAC remuxed into `.m4a`.
    public var id: String
    /// Size in bytes of the original file.
    public var size: Int64
    /// Extension of the stored file, so AVFoundation can infer its format: "m4a" for remuxed FLAC.
    public var fileExtension: String
    /// Whether its file is on this device: false for a track not downloaded yet (its ID provisional) or evicted from
    /// the cache (plan D25).
    public var stored: Bool

    public init(id: String, size: Int64, fileExtension: String, stored: Bool = true) {
        self.id = id
        self.size = size
        self.fileExtension = fileExtension
        self.stored = stored
    }

    /// The ID of a track never downloaded, from where it is (plan D25): it becomes the SHA-256 on the first download
    /// (`LibraryDatabase.promote`). A SHA-256 is hex, so it never starts with "~".
    public static func provisionalID(sourceID: SourceID, path: String) -> TrackID {
        "~\(sourceID)/\(path)"
    }

    public static func isProvisional(_ id: TrackID) -> Bool {
        id.hasPrefix("~")
    }

    /// The source and path a provisional ID names; nil for any other.
    public static func location(ofProvisional id: TrackID) -> (sourceID: SourceID, path: String)? {
        guard isProvisional(id), let slash = id.firstIndex(of: "/"),
            let sourceID = SourceID(id[id.index(after: id.startIndex)..<slash])
        else { return nil }
        return (sourceID, String(id[id.index(after: slash)...]))
    }
}

/// The tags read from one blob. Deleted with its blob.
public struct Track: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    public var blobID: String
    public var title: String?
    public var artist: String? { didSet { updateAlbumKey() } }
    public var albumArtist: String? { didSet { updateAlbumKey() } }
    public var album: String? { didSet { updateAlbumKey() } }
    /// The album this track belongs to (plan D14), nil without an album tag. Derived from the tags above and kept
    /// as a column, indexed, so albums group and filter in SQL.
    public private(set) var albumKey: AlbumID?
    public var discNumber: Int?
    public var trackNumber: Int?
    public var year: Int?
    /// Seconds.
    public var duration: Double
    /// Every tag as read, uppercase keys (Vorbis comment names; M4A atoms mapped to them), in file order.
    /// ReplayGain (D12) is read from here, and MusicBrainz IDs will be, without rescanning.
    public var tags: [String: [String]]
    /// The cover's id in the `ArtworkStore`; many tracks share one.
    public var artworkID: String?
    /// Codec, sample rate and bit depth as read at import; nil when the file didn't say.
    public var format: AudioFormat?

    public init(
        blobID: String,
        title: String? = nil,
        artist: String? = nil,
        albumArtist: String? = nil,
        album: String? = nil,
        discNumber: Int? = nil,
        trackNumber: Int? = nil,
        year: Int? = nil,
        duration: Double,
        tags: [String: [String]] = [:],
        artworkID: String? = nil,
        format: AudioFormat? = nil
    ) {
        self.blobID = blobID
        self.title = title
        self.artist = artist
        self.albumArtist = albumArtist
        self.album = album
        self.discNumber = discNumber
        self.trackNumber = trackNumber
        self.year = year
        self.duration = duration
        self.tags = tags
        self.artworkID = artworkID
        self.format = format
        updateAlbumKey()  // property observers don't run inside init
    }

    /// Plan D14: the album artist (else the artist) plus the album title, trimmed and lowercased in Swift, which
    /// folds every script's case: SQLite's `lower()` and `NOCASE` only fold ASCII, so "Éxitos" and "éxitos" would split.
    /// Discs aren't part of it, so they join in one album.
    private mutating func updateAlbumKey() {
        func clean(_ tag: String?) -> String? {
            tag.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }.flatMap { $0.isEmpty ? nil : $0 }
        }
        albumKey = clean(album).map { (clean(albumArtist) ?? clean(artist) ?? "") + "\u{1F}" + $0 }
    }
}

/// One file path in a source and the blob its content is stored as. Many paths can share a blob (plan D8).
public struct SyncEntry: Codable, Equatable, Sendable, FetchableRecord, PersistableRecord {
    public var sourceID: Int64
    /// Relative to the source's root, "/"-separated, no leading slash: "Artist/Album/01 Song.flac".
    public var path: String
    /// Size in bytes when it was stored; with `modified` (and `etag`), how a rescan spots a changed file.
    public var size: Int64
    public var modified: Date
    public var etag: String?
    public var blobID: String

    public init(sourceID: Int64, path: String, size: Int64, modified: Date, etag: String? = nil, blobID: String) {
        self.sourceID = sourceID
        self.path = path
        self.size = size
        self.modified = modified
        self.etag = etag
        self.blobID = blobID
    }

    // Stored as Date's own Double, so a date reads back exactly equal: GRDB's default text format keeps only
    // milliseconds, and every rescan would see the file as changed.
    public static func databaseDateEncodingStrategy(for column: String) -> DatabaseDateEncodingStrategy {
        .timeIntervalSinceReferenceDate
    }

    public static func databaseDateDecodingStrategy(for column: String) -> DatabaseDateDecodingStrategy {
        .timeIntervalSinceReferenceDate
    }
}
