import Foundation

/// When a shared record last changed, and on which device (plan D31): the latest change wins, the device breaking a
/// tie between two at the same instant.
public struct Stamp: Codable, Hashable, Comparable, Sendable {
    public var date: Date
    public var device: UUID

    public init(date: Date, device: UUID) {
        self.date = date
        self.device = device
    }

    public static func < (a: Stamp, b: Stamp) -> Bool {
        (a.date, a.device.uuidString) < (b.date, b.device.uuidString)
    }
}

/// A shared record as last changed: its value, or nil once deleted, so a deletion travels as any other change (a
/// tombstone).
public struct Stamped<Value: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    public var value: Value?
    public var stamp: Stamp

    public init(_ value: Value?, _ stamp: Stamp) {
        self.value = value
        self.stamp = stamp
    }
}

/// A server, as every device shares it (plan D31): its password, what it keeps downloaded and whether it's paused are
/// each device's own.
public struct SharedSource: Codable, Equatable, Sendable {
    public var kind: String
    public var name: String
    public var url: URL?
    public var user: String?
    public var folders: [String]

    public init(kind: String, name: String, url: URL?, user: String?, folders: [String]) {
        self.kind = kind
        self.name = name
        self.url = url
        self.user = user
        self.folders = folders
    }
}

/// A server as every device knows it, whether or not servers sync (plan D31): what tells that two devices added the
/// same one, so a folder's rules and what's hidden from albums match on both.
public struct ServerIdentity: Codable, Hashable, Comparable, Sendable {
    public var kind: String
    public var url: URL?
    public var user: String?

    public init(kind: String, url: URL?, user: String?) {
        self.kind = kind
        self.url = url
        self.user = user
    }

    public static func < (a: Self, b: Self) -> Bool {
        (a.kind, a.url?.absoluteString ?? "", a.user ?? "") < (b.kind, b.url?.absoluteString ?? "", b.user ?? "")
    }
}

/// What each device picks to sync or not (plan D31), a row of the table each.
public enum SharedKind: String, CaseIterable, Sendable {
    case servers, playlists, plays, playback, settings
}

/// A playlist as every device shares it: its rules, whether it's on the shelf, and a custom one's name and tracks.
/// Its queue is each device's own.
public struct SharedPlaylist: Codable, Equatable, Sendable {
    public var rules: PlaybackRules
    public var listed: Bool
    public var name: String?
    public var tracks: [SharedTrack]?

    public init(rules: PlaybackRules, listed: Bool, name: String? = nil, tracks: [SharedTrack]? = nil) {
        self.rules = rules
        self.listed = listed
        self.name = name
        self.tracks = tracks
    }
}

/// A custom playlist's track, named both ways a device may know it: by its SHA-256 once downloaded, and by where it
/// is on a server, the only name of a track another device plays on demand (plan D25).
public struct SharedTrack: Codable, Hashable, Sendable {
    public var id: TrackID?
    /// The source's shared ID and the path in it.
    public var source: String?
    public var path: String?

    public init(id: TrackID?, source: String? = nil, path: String? = nil) {
        self.id = id
        self.source = source
        self.path = path
    }
}

/// What a device has loaded to play, so another one carries on from there (plan D31): its playlist's shared key and
/// queue, the tracks named as a custom playlist's are.
public struct SharedQueue: Codable, Equatable, Sendable {
    public var playlist: String
    /// Natural order, as `QueueState.trackIDs`.
    public var tracks: [SharedTrack]
    public var order: [Int]
    public var position: Int
    public var elapsed: TimeInterval

    public init(playlist: String, tracks: [SharedTrack], order: [Int], position: Int, elapsed: TimeInterval) {
        self.playlist = playlist
        self.tracks = tracks
        self.order = order
        self.position = position
        self.elapsed = elapsed
    }
}

/// A preference shared between devices: a `UserDefaults` value of one of the kinds the app keeps.
public enum PreferenceValue: Codable, Hashable, Sendable {
    case bool(Bool)
    case number(Double)
    case string(String)

    public init(from decoder: any Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else if let number = try? container.decode(Double.self) {
            self = .number(number)
        } else {
            self = .string(try container.decode(String.self))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .bool(let bool): try container.encode(bool)
        case .number(let number): try container.encode(number)
        case .string(let string): try container.encode(string)
        }
    }
}

/// One device's plays of one track (plan D17): its count ever, its last, and the dates of its recent ones, which
/// Most Played's periods count (D23).
public struct DevicePlays: Codable, Equatable, Sendable {
    public var count: Int
    public var last: Date
    public var recent: [Date]

    public init(count: Int, last: Date, recent: [Date] = []) {
        self.count = count
        self.last = last
        self.recent = recent
    }

    /// Both: a device's count only grows, so the larger is the later; the recent dates of both.
    public func merging(_ other: DevicePlays) -> DevicePlays {
        DevicePlays(
            count: max(count, other.count), last: max(last, other.last),
            recent: Array(Set(recent).union(other.recent)).sorted())
    }
}

/// What devices share (plan D31), as a `.salem` package carries it, keyed by IDs every device agrees on: a source's
/// UUID rather than its row's, a track's SHA-256. Merging is idempotent, commutative and associative, so any device can
/// merge any packages in any order, any number of times, and all end up the same.
public struct SharedState: Codable, Equatable, Sendable {
    /// By the source's UUID.
    public var sources: [String: Stamped<SharedSource>] = [:]
    /// By a key naming the playlist's source (`LibraryDatabase` makes them).
    public var playlists: [String: Stamped<SharedPlaylist>] = [:]
    /// The folders hidden from albums (plan D19), by source UUID and path; a folder shown again has a tombstone.
    public var hiddenFromAlbums: [String: Stamped<Bool>] = [:]
    /// By `UserDefaults` key.
    public var preferences: [String: Stamped<PreferenceValue>] = [:]
    /// Each device's own plays, by device UUID, then track.
    public var plays: [String: [TrackID: DevicePlays]] = [:]
    /// Every server's identity by its UUID, which travels even while servers don't.
    public var identities: [String: ServerIdentity] = [:]
    /// What each device has loaded to play, by device UUID, stamped when it last played.
    public var queues: [String: Stamped<SharedQueue>] = [:]

    public init() {}

    /// Only the kinds a device syncs (plan D31): the others neither sent nor taken. Hide From Albums goes with
    /// playlists; servers' identities always go.
    public func keeping(_ kinds: Set<SharedKind>) -> SharedState {
        var kept = self
        if !kinds.contains(.servers) { kept.sources = [:] }
        if !kinds.contains(.playlists) { (kept.playlists, kept.hiddenFromAlbums) = ([:], [:]) }
        if !kinds.contains(.plays) { kept.plays = [:] }
        if !kinds.contains(.playback) { kept.queues = [:] }
        if !kinds.contains(.settings) { kept.preferences = [:] }
        return kept
    }

    public func merging(_ other: SharedState) -> SharedState {
        var merged = self
        merged.sources = Self.latest(sources, other.sources)
        merged.playlists = Self.latest(playlists, other.playlists)
        merged.hiddenFromAlbums = Self.latest(hiddenFromAlbums, other.hiddenFromAlbums)
        merged.preferences = Self.latest(preferences, other.preferences)
        merged.plays = plays.merging(other.plays) { $0.merging($1) { $0.merging($1) } }
        // An identity has no stamp: an address edited on one device and not yet on another picks the same one on all.
        merged.identities = identities.merging(other.identities) { max($0, $1) }
        merged.queues = Self.latest(queues, other.queues)
        return merged
    }

    /// Each record as last changed. A stamp names one change, so two records with the same one are the same.
    private static func latest<Value>(
        _ a: [String: Stamped<Value>], _ b: [String: Stamped<Value>]
    ) -> [String: Stamped<Value>] {
        a.merging(b) { $1.stamp > $0.stamp ? $1 : $0 }
    }
}

/// Where devices leave their `.salem` packages for each other (plan D31): a folder on a WebDAV server, iCloud Drive.
/// Each device writes only its own, so none waits for another or locks.
public protocol DevicePackages: Sendable {
    /// Each device's package there, as it last wrote it.
    func read() async throws -> [UUID: Data]
    /// Puts `device`'s package in place of its last one, whole or not at all.
    func write(_ package: Data, of device: UUID) async throws
}
