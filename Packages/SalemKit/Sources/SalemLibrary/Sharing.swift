import Foundation
import GRDB
import SalemCore

// Sync between devices (plan D31): what this library shares, as a `SharedState` in IDs every device agrees on, and
// applying another device's. Each shared record carries when it last changed and on which device (`changedAt`,
// `changedBy`, set where it's written); a deletion leaves a tombstone.
extension LibraryDatabase {
    /// How long a play's date is shared: Most Played's longest period (D23). Older plays travel as counts.
    static let recentPlays: TimeInterval = 30 * 86_400

    /// What this library shares, as of `now`, with what it has loaded to play.
    public func sharedState(now: Date) async throws -> SharedState {
        try await writer.read { db in
            var state = try Self.sharedState(now: now, db)
            if let queue = try Self.sharedQueue(db) { state.queues[try Self.device(db).uuidString] = queue }
            return state
        }
    }

    /// This device's ID among those that share a library.
    public func deviceID() async throws -> UUID {
        try await writer.read { try Self.device($0) }
    }

    /// Notes the shared preferences as they are now: a value that differs from the last one synced is a change made
    /// here, stamped `now`.
    public func notePreferences(_ preferences: [String: PreferenceValue], now: Date) async throws {
        try await writer.write { db in
            let known = try Self.sharedState(now: now, db).preferences
            for (key, value) in preferences where known[key]?.value != value {
                try Self.savePreference(key, value, Stamp(date: now, device: Self.device(db)), db)
            }
        }
    }

    /// What applying another device's state leaves to the app.
    public struct SharedChanges: Equatable, Sendable {
        /// The preferences another device changed, to set.
        public var preferences: [String: PreferenceValue] = [:]
        /// The servers another device added or changed, to sync.
        public var changedSources: [SourceID] = []
        /// The servers another device removed, to remove with their music, as the user would (`SyncCenter.remove`).
        public var removedSources: [SourceID] = []
        /// Whether anything was taken: views reload only then.
        public var changedAnything = false
        /// What changed, to tell the user.
        public var summary = Summary()
        /// What another device played later than anything here, for the player to take if nothing plays.
        public var queue: TakenQueue?
    }

    /// Another device's queue in this library's track IDs: the player reconciles it with the playlist's tracks here.
    public struct TakenQueue: Equatable, Sendable {
        public var source: PlaylistSource
        public var state: QueueState
        public var playedAt: Date
    }

    /// What another device's state changed here, to show after an import (plan D31): names where there are few,
    /// counts where there are many. The app words it (D28).
    public struct Summary: Equatable, Sendable {
        public var serversAdded: [String] = []
        public var serversChanged: [String] = []
        public var serversRemoved: [String] = []
        /// Custom playlists, by name.
        public var playlistsCreated: [String] = []
        public var playlistsChanged: [String] = []
        public var playlistsDeleted: [String] = []
        /// Folder and album playlists whose rules or place on the shelf changed.
        public var playlistRulesChanged = 0
        /// Folders hidden from albums or shown again, by path.
        public var foldersHidden: [String] = []
        public var foldersShown: [String] = []
        public var settingsChanged = 0
        public var tracksWithNewPlays = 0

        public var isEmpty: Bool { self == Summary() }
    }

    /// Takes every record of `state` changed later than here (plan D31): sources, playlists, hidden folders and
    /// preferences, deletions included; other devices' plays are kept as their largest counts. A playlist or hidden
    /// folder of a source this library hasn't got is left out. `others` is what other devices sent, when `state` is
    /// it merged with this library's own: joining the same server added on both needs to know what they hold.
    @discardableResult
    public func apply(_ state: SharedState, from others: SharedState? = nil, now: Date) async throws -> SharedChanges {
        try await writer.write { db in
            var state = state
            var local = try Self.sharedState(now: now, db)
            let device = try Self.device(db)
            var changes = SharedChanges()
            // A stamp more than a day ahead is a clock gone wrong (or a made-up file): it would beat every edit after.
            let latest = now.addingTimeInterval(86_400)
            func isNewer<Value>(_ record: Stamped<Value>, than mine: Stamped<Value>?) -> Bool {
                let newer = record.stamp.date <= latest && (mine.map { record.stamp > $0.stamp } ?? true)
                if newer { changes.changedAnything = true }
                return newer
            }

            // The same server added on several devices before they synced is one source: all take the smallest ID.
            // Taken here, this device's records are compared under it; the others are aliases, which a device takes on
            // its next sync, and what it shares under its own ID meanwhile waits. Told by identities, which travel even
            // while servers don't; a package from before them names each server in its record.
            let incoming = others ?? state
            var identities = incoming.identities
            for (key, record) in incoming.sources where identities[key] == nil {
                if let shared = record.value {
                    identities[key] = ServerIdentity(kind: shared.kind, url: shared.url, user: shared.user)
                }
            }
            var aliases: Set<String> = []
            for mine in try Source.filter(sql: "kind NOT IN ('documents', 'opened')").fetchAll(db) {
                let same = Set(
                    identities.filter { key, identity in
                        local.sources[key] == nil && identity.kind == mine.kind.rawValue
                            && identity.url?.absoluteString == mine.url?.absoluteString && identity.user == mine.user
                    }.keys)
                guard let smallest = same.min() else { continue }
                if smallest < mine.sharedID {
                    try db.execute(sql: "UPDATE source SET sharedID = ? WHERE id = ?", arguments: [smallest, mine.id])
                    local = try Self.sharedState(now: now, db)
                    // This library's own record under its old ID, in `state` when merged with it, isn't another server.
                    state.sources[mine.sharedID] = nil
                    aliases.formUnion(same.subtracting([smallest]))
                } else {
                    aliases.formUnion(same)
                }
            }

            for (key, record) in state.sources where key != Source.documentsSharedID && !aliases.contains(key) {
                guard isNewer(record, than: local.sources[key]) else { continue }
                var source = try Source.filter(Column("sharedID") == key).fetchOne(db)
                if let shared = record.value, let kind = Source.Kind(rawValue: shared.kind) {
                    if source == nil {
                        source = Source(kind: kind, name: shared.name)
                        changes.summary.serversAdded.append(shared.name)
                    } else if local.sources[key]?.value != shared {
                        changes.summary.serversChanged.append(shared.name)
                    }
                    source!.sharedID = key
                    source!.name = shared.name
                    source!.url = shared.url
                    source!.user = shared.user
                    source!.folders = shared.folders
                    try source!.save(db)
                    changes.changedSources.append(source!.id!)
                    try Self.restamp("source", key, record.stamp, where: "sharedID = ?", [key], db)
                } else {
                    if let source, let id = source.id {
                        changes.removedSources.append(id)
                        changes.summary.serversRemoved.append(source.name)
                    }
                    try Self.bury("source", key, record.stamp, db)
                }
            }

            // A server removed elsewhere and not yet here (the app quit before removing it) is asked for again.
            for id in try Int64.fetchAll(
                db,
                sql: "SELECT id FROM source WHERE sharedID IN (SELECT key FROM tombstone WHERE kind = 'source')")
            where !changes.removedSources.contains(id) {
                changes.removedSources.append(id)
            }

            let sources = try Self.sourceIDs(db)
            for (key, record) in state.playlists {
                guard let source = Self.playlistSource(sharedKey: key, sources: sources),
                    isNewer(record, than: local.playlists[key])
                else { continue }
                let column = try Self.key(of: source)
                let isCustom = if case .custom = source { true } else { false }
                let before = try Row.fetchOne(
                    db, sql: "SELECT listed, name FROM playlist WHERE source = ?", arguments: [column])
                guard let shared = record.value else {
                    try db.execute(sql: "DELETE FROM playlist WHERE source = ?", arguments: [column])
                    if db.changesCount > 0 {
                        if isCustom {
                            changes.summary.playlistsDeleted.append(before?["name"] ?? "")
                        } else {
                            changes.summary.playlistRulesChanged += 1
                        }
                    }
                    try Self.bury("playlist", key, record.stamp, db)
                    continue
                }
                let existing = try Playlist.filter(Column("source") == column).fetchOne(db)
                if isCustom {
                    if existing == nil {
                        changes.summary.playlistsCreated.append(shared.name ?? "")
                    } else if local.playlists[key]?.value != shared {
                        changes.summary.playlistsChanged.append(shared.name ?? "")
                    }
                } else if existing?.rules != shared.rules || before?["listed"] != shared.listed {
                    changes.summary.playlistRulesChanged += 1
                }
                var playlist = existing ?? Playlist(source: source, rules: shared.rules)
                playlist.rules = shared.rules
                try playlist.save(db)
                try db.execute(
                    sql: "UPDATE playlist SET listed = ?, name = ? WHERE id = ?",
                    arguments: [shared.listed, shared.name, playlist.id])
                if let tracks = shared.tracks {
                    try db.execute(sql: "DELETE FROM playlistTrack WHERE playlistID = ?", arguments: [playlist.id])
                    var seen = Set<TrackID>()
                    for track in try tracks.compactMap({ try Self.trackID(of: $0, sources: sources, db) })
                    where seen.insert(track).inserted {
                        try db.execute(
                            sql: "INSERT INTO playlistTrack (playlistID, position, blobID) VALUES (?, ?, ?)",
                            arguments: [playlist.id, seen.count - 1, track])
                    }
                }
                try Self.restamp("playlist", key, record.stamp, where: "id = ?", [playlist.id], db)
            }

            for (key, record) in state.hiddenFromAlbums {
                guard let folder = Self.folder(sharedKey: key, sources: sources),
                    isNewer(record, than: local.hiddenFromAlbums[key])
                else { continue }
                if record.value == true {
                    try db.execute(
                        sql: "INSERT OR IGNORE INTO hiddenFromAlbums (sourceID, path) VALUES (?, ?)",
                        arguments: [folder.sourceID, folder.path])
                    if db.changesCount > 0 { changes.summary.foldersHidden.append(folder.path) }
                    try Self.restamp(
                        "hidden", key, record.stamp, where: "sourceID = ? AND path = ?",
                        [folder.sourceID, folder.path],
                        db)
                } else {
                    try db.execute(
                        sql: "DELETE FROM hiddenFromAlbums WHERE sourceID = ? AND path = ?",
                        arguments: [folder.sourceID, folder.path])
                    if db.changesCount > 0 { changes.summary.foldersShown.append(folder.path) }
                    try Self.bury("hidden", key, record.stamp, db)
                }
            }

            for (key, record) in state.preferences where isNewer(record, than: local.preferences[key]) {
                guard let value = record.value else { continue }
                try Self.savePreference(key, value, record.stamp, db)
                changes.preferences[key] = value
            }

            changes.summary.settingsChanged = changes.preferences.count

            let since = now.addingTimeInterval(-Self.recentPlays).timeIntervalSince1970
            var played = Set<TrackID>()
            for (other, plays) in state.plays where other != device.uuidString {
                for (track, play) in plays where !Blob.isProvisional(track) && local.plays[other]?[track] != play {
                    try db.execute(
                        sql: """
                            INSERT INTO devicePlay (device, blobID, count, lastPlayedAt) VALUES (?, ?, ?, ?)
                            ON CONFLICT (device, blobID) DO UPDATE SET count = MAX(count, excluded.count),
                                lastPlayedAt = MAX(lastPlayedAt, excluded.lastPlayedAt)
                            WHERE excluded.count > count OR excluded.lastPlayedAt > lastPlayedAt
                            """, arguments: [other, track, play.count, play.last.timeIntervalSince1970])
                    if db.changesCount > 0 { played.insert(track) }
                    for date in play.recent.map(\.timeIntervalSince1970) where date >= since {
                        try db.execute(
                            sql: "INSERT OR IGNORE INTO devicePlayDate (device, blobID, playedAt) VALUES (?, ?, ?)",
                            arguments: [other, track, date])
                        if db.changesCount > 0 { played.insert(track) }
                    }
                }
            }
            changes.summary.tracksWithNewPlays = played.count
            if !played.isEmpty { changes.changedAnything = true }
            try db.execute(sql: "DELETE FROM devicePlayDate WHERE playedAt < ?", arguments: [since])

            // What another device played last, if later than anything played here. Taken, this device sends it on
            // stamped as there, so it never comes back as newer.
            let playedHere = try Double.fetchOne(db, sql: "SELECT MAX(playedAt) FROM playlistState") ?? -.infinity
            if let newest = state.queues.filter({ $0.key != device.uuidString }).values.max(by: { $0.stamp < $1.stamp }
            ),
                let shared = newest.value, newest.stamp.date <= latest,
                newest.stamp.date.timeIntervalSinceReferenceDate > playedHere,
                shared.order.allSatisfy(shared.tracks.indices.contains),  // a package may come from anyone
                let source = Self.playlistSource(sharedKey: shared.playlist, sources: sources)
            {
                // A track this library can't name keeps a name of its own, which the player's reconcile leaves out.
                // ponytail: two lookups a track, in the write, even when the player then refuses it (something plays):
                // a 20,000-track queue holds the write for a moment at each sync. Map them in one `json_each` join if
                // that shows.
                let trackIDs = try shared.tracks.enumerated().map { index, track in
                    try Self.trackID(of: track, sources: sources, db) ?? "~?/\(index)"
                }
                let state = QueueState(
                    trackIDs: trackIDs, order: shared.order, position: shared.position, elapsed: shared.elapsed)
                changes.queue = TakenQueue(source: source, state: state, playedAt: newest.stamp.date)
            }
            return changes
        }
    }

    static func sharedState(now: Date, _ db: Database) throws -> SharedState {
        var state = SharedState()
        // Not the files opened only to play (plan D33): neither the source nor its playlist travels.
        let sources = try Source.filter(sql: "kind != 'opened'").fetchAll(db)
        let sharedIDs = Dictionary(uniqueKeysWithValues: sources.compactMap { s in s.id.map { ($0, s.sharedID) } })
        let stamps = try Row.fetchAll(db, sql: "SELECT * FROM tombstone")
        for row in stamps {
            let stamp = try Self.stamp(of: row)!
            let key: String = row["key"]
            switch row["kind"] as String {
            case "source": state.sources[key] = Stamped(nil, stamp)
            case "playlist": state.playlists[key] = Stamped(nil, stamp)
            case "hidden": state.hiddenFromAlbums[key] = Stamped(nil, stamp)
            default: break
            }
        }
        // A record changed after its tombstone was made again: it's the later one that counts.
        func put<Value>(_ record: Stamped<Value>, _ key: String, in records: inout [String: Stamped<Value>]) {
            if records[key].map({ record.stamp > $0.stamp }) ?? true { records[key] = record }
        }

        for row in try Row.fetchAll(db, sql: "SELECT * FROM source WHERE kind NOT IN ('documents', 'opened')") {
            let source = try Source(row: row)
            state.identities[source.sharedID] = ServerIdentity(
                kind: source.kind.rawValue, url: source.url, user: source.user)
            guard let stamp = try Self.stamp(of: row) else { continue }
            let shared = SharedSource(
                kind: source.kind.rawValue, name: source.name, url: source.url, user: source.user,
                folders: source.folders)
            put(Stamped(shared, stamp), source.sharedID, in: &state.sources)
        }

        var tracks: [Int64: [TrackID]] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT playlistID, blobID FROM playlistTrack ORDER BY position") {
            tracks[row[0], default: []].append(row[1])
        }
        var locations: [TrackID: (sourceID: SourceID, path: String)] = [:]
        for row in try Row.fetchAll(
            db,
            sql: """
                SELECT blobID, sourceID, MIN(path) FROM syncEntry
                WHERE blobID IN (SELECT blobID FROM playlistTrack) GROUP BY blobID
                """)
        {
            locations[row[0]] = (row[1], row[2])
        }
        for row in try Row.fetchAll(db, sql: "SELECT * FROM playlist WHERE changedAt IS NOT NULL") {
            let playlist = try Playlist(row: row)
            guard let stamp = try Self.stamp(of: row), let id = playlist.id,
                let key = Self.sharedKey(of: playlist.source, sharedIDs: sharedIDs)
            else { continue }
            var shared = SharedPlaylist(rules: playlist.rules, listed: row["listed"], name: row["name"])
            if case .custom = playlist.source {
                shared.tracks = (tracks[id] ?? []).map {
                    Self.sharedTrack($0, at: locations[$0], sharedIDs: sharedIDs)
                }
            }
            put(Stamped(shared, stamp), key, in: &state.playlists)
        }

        for row in try Row.fetchAll(db, sql: "SELECT * FROM hiddenFromAlbums WHERE changedAt IS NOT NULL") {
            guard let stamp = try Self.stamp(of: row), let source = sharedIDs[row["sourceID"]] else { continue }
            put(Stamped(true, stamp), "\(source)/\(row["path"] as String)", in: &state.hiddenFromAlbums)
        }

        for row in try Row.fetchAll(db, sql: "SELECT * FROM sharedPreference") {
            let value = try JSONDecoder().decode(PreferenceValue.self, from: Data((row["value"] as String).utf8))
            state.preferences[row["key"]] = Stamped(value, try Self.stamp(of: row)!)
        }

        let since = now.addingTimeInterval(-Self.recentPlays).timeIntervalSince1970
        let device = try Self.device(db).uuidString
        for (table, dates, own) in [("trackPlay", "play", true), ("devicePlay", "devicePlayDate", false)] {
            var recent: [String: [TrackID: [Date]]] = [:]
            for row in try Row.fetchAll(
                db,
                sql: own
                    ? "SELECT ? AS device, blobID, playedAt FROM \(dates) WHERE playedAt >= ? ORDER BY playedAt"
                    : "SELECT device, blobID, playedAt FROM \(dates) WHERE playedAt >= ? ORDER BY playedAt",
                arguments: own ? [device, since] : [since])
            {
                recent[row[0], default: [:]][row[1], default: []].append(Date(timeIntervalSince1970: row[2]))
            }
            for row in try Row.fetchAll(
                db,
                sql: own
                    ? "SELECT ? AS device, blobID, count, lastPlayedAt FROM \(table)"
                    : "SELECT device, blobID, count, lastPlayedAt FROM \(table)",
                arguments: own ? [device] : [])
            {
                let (device, track): (String, TrackID) = (row[0], row[1])
                state.plays[device, default: [:]][track] = DevicePlays(
                    count: row[2], last: Date(timeIntervalSince1970: row[3]), recent: recent[device]?[track] ?? [])
            }
        }
        return state
    }

    /// What this library has loaded to play: the playlist played last and its queue, stamped when it last played.
    ///
    /// ponytail: the queue goes whole, ~150 bytes a track before the zip's deflate, at each sync. Send only the rest of
    /// the cycle if a 20,000-track shuffle makes syncs slow.
    static func sharedQueue(_ db: Database) throws -> Stamped<SharedQueue>? {
        guard let state = try PlaylistState.order(Column("playedAt").desc).fetchOne(db),
            let playlist = try Playlist.fetchOne(db, id: state.playlistID),
            !isOpened(playlist.source, try openedSourceIDs(db)),  // a file opened only to play stays here (D33)
            let key = try sharedKey(of: playlist.source, db)
        else { return nil }
        var locations: [TrackID: (sourceID: SourceID, path: String)] = [:]
        for row in try Row.fetchAll(
            db,
            sql: """
                SELECT blobID, sourceID, MIN(path) FROM syncEntry
                WHERE blobID IN (SELECT value FROM playlistState, json_each(queue, '$.trackIDs') WHERE playlistID = ?)
                GROUP BY blobID
                """, arguments: [state.playlistID])
        {
            locations[row[0]] = (row[1], row[2])
        }
        let sharedIDs = Dictionary(uniqueKeysWithValues: try sourceIDs(db).map { ($1, $0) })
        let queue = SharedQueue(
            playlist: key,
            tracks: state.queue.trackIDs.map { sharedTrack($0, at: locations[$0], sharedIDs: sharedIDs) },
            order: state.queue.order, position: state.queue.position, elapsed: state.queue.elapsed)
        return Stamped(queue, Stamp(date: state.playedAt, device: try device(db)))
    }

    static func device(_ db: Database) throws -> UUID {
        try String.fetchOne(db, sql: "SELECT id FROM device").flatMap(UUID.init(uuidString:))!
    }

    /// Stamps the rows of `table` matching `condition` as changed now on this device.
    static func stamp(_ table: String, where condition: String, _ arguments: StatementArguments, _ db: Database) throws
    {
        try db.execute(
            sql: "UPDATE \(table) SET changedAt = ?, changedBy = (SELECT id FROM device) WHERE \(condition)",
            arguments: [Date().timeIntervalSinceReferenceDate] + arguments)
    }

    /// Notes that the record `key` of `kind` was deleted here, now.
    static func bury(_ kind: String, _ key: String, _ db: Database) throws {
        try bury(kind, key, Stamp(date: Date(), device: device(db)), db)
    }

    private static func bury(_ kind: String, _ key: String, _ stamp: Stamp, _ db: Database) throws {
        try db.execute(
            sql: "INSERT OR REPLACE INTO tombstone (kind, key, changedAt, changedBy) VALUES (?, ?, ?, ?)",
            arguments: [kind, key, stamp.date.timeIntervalSinceReferenceDate, stamp.device.uuidString])
    }

    /// Gives the rows of a record taken from another device that device's stamp, and drops its tombstone.
    private static func restamp(
        _ kind: String, _ key: String, _ stamp: Stamp, where condition: String, _ arguments: StatementArguments,
        _ db: Database
    ) throws {
        let table = ["source": "source", "playlist": "playlist", "hidden": "hiddenFromAlbums"][kind]!
        try db.execute(
            sql: "UPDATE \(table) SET changedAt = ?, changedBy = ? WHERE \(condition)",
            arguments: [stamp.date.timeIntervalSinceReferenceDate, stamp.device.uuidString] + arguments)
        try db.execute(sql: "DELETE FROM tombstone WHERE kind = ? AND key = ?", arguments: [kind, key])
    }

    private static func savePreference(_ key: String, _ value: PreferenceValue, _ stamp: Stamp, _ db: Database) throws {
        try db.execute(
            sql: "INSERT OR REPLACE INTO sharedPreference (key, value, changedAt, changedBy) VALUES (?, ?, ?, ?)",
            arguments: [
                key, String(decoding: try JSONEncoder().encode(value), as: UTF8.self),
                stamp.date.timeIntervalSinceReferenceDate, stamp.device.uuidString,
            ])
    }

    private static func stamp(of row: Row) throws -> Stamp? {
        guard let date: Double = row["changedAt"], let device = UUID(uuidString: row["changedBy"]) else { return nil }
        return Stamp(date: Date(timeIntervalSinceReferenceDate: date), device: device)
    }

    private static func sourceIDs(_ db: Database) throws -> [String: SourceID] {
        Dictionary(
            uniqueKeysWithValues: try Row.fetchAll(db, sql: "SELECT sharedID, id FROM source").map { ($0[0], $0[1]) })
    }

    /// What every device calls the playlist of `source`; nil for a folder of a source without a shared ID.
    static func sharedKey(of source: PlaylistSource, sharedIDs: [SourceID: String]) -> String? {
        switch source {
        case .folder(let id, let path): sharedIDs[id].map { "folder/\($0)/\(path)" }
        case .album(let id): "album/\(id)"
        case .custom(let id): "custom/\(id.uuidString)"
        case .mostPlayed(let period): "mostPlayed/\(period.rawValue)"
        }
    }

    static func sharedKey(of source: PlaylistSource, _ db: Database) throws -> String? {
        sharedKey(of: source, sharedIDs: Dictionary(uniqueKeysWithValues: try sourceIDs(db).map { ($1, $0) }))
    }

    static func playlistSource(sharedKey key: String, sources: [String: SourceID]) -> PlaylistSource? {
        let parts = key.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2 else { return nil }
        switch parts[0] {
        case "folder": return folder(sharedKey: parts[1], sources: sources).map(PlaylistSource.folder)
        case "album": return .album(id: parts[1])
        case "custom": return UUID(uuidString: parts[1]).map { .custom(id: $0) }
        case "mostPlayed": return PlayPeriod(rawValue: parts[1]).map { .mostPlayed(period: $0) }
        default: return nil
        }
    }

    /// The folder `<source's shared ID>/<path>` names here; nil if this library hasn't got that source.
    static func folder(sharedKey key: String, sources: [String: SourceID]) -> Folder? {
        let parts = key.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 2, let id = sources[parts[0]] else { return nil }
        return Folder(sourceID: id, path: parts[1])
    }

    /// What this library calls a track of another device's custom playlist: its SHA-256 if the file is here; else the
    /// track at its path, as this device may play it on demand; else, on a server, the provisional ID its path will get
    /// (plan D25), which the scanner hands to the stored track if it's downloaded directly; else its SHA-256.
    private static func trackID(of track: SharedTrack, sources: [String: SourceID], _ db: Database) throws -> TrackID? {
        if let id = track.id, try Blob.exists(db, id: id) { return id }
        guard let shared = track.source, let path = track.path else { return track.id }
        // On a server this library hasn't got: kept by its shared name, so the playlist is passed on whole.
        guard let sourceID = sources[shared] else { return track.id ?? "~\(shared)/\(path)" }
        if let id = try String.fetchOne(
            db, sql: "SELECT blobID FROM syncEntry WHERE sourceID = ? AND path = ?", arguments: [sourceID, path])
        {
            return id
        }
        return shared == Source.documentsSharedID && track.id != nil
            ? track.id : Blob.provisionalID(sourceID: sourceID, path: path)
    }

    /// How every device names `track`, stored at `location` here if it was downloaded (plan D31).
    static func sharedTrack(
        _ track: TrackID, at location: (sourceID: SourceID, path: String)?, sharedIDs: [SourceID: String]
    ) -> SharedTrack {
        if let (source, path) = elsewhere(track) { return SharedTrack(id: nil, source: source, path: path) }
        let location = Blob.location(ofProvisional: track) ?? location
        return SharedTrack(
            id: Blob.isProvisional(track) ? nil : track, source: location.flatMap { sharedIDs[$0.sourceID] },
            path: location?.path)
    }

    /// The server and path of a custom playlist's track on a server this library hasn't got (`trackID(of:)`): a
    /// provisional ID that names the server by its shared ID rather than its row.
    static func elsewhere(_ track: TrackID) -> (source: String, path: String)? {
        guard Blob.isProvisional(track), Blob.location(ofProvisional: track) == nil,
            let slash = track.firstIndex(of: "/")
        else { return nil }
        return (
            String(track[track.index(after: track.startIndex)..<slash]), String(track[track.index(after: slash)...])
        )
    }
}
