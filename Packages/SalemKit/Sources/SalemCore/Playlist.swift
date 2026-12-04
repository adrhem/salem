// SalemCore: pure logic (models, playlist rules, queue and shuffle engine). Foundation only.

import Foundation

/// A track's identity: the SHA-256 of its file (plan D8), so a file present in two folders is one track.
public typealias TrackID = String

/// File extensions Salem imports, lowercased: from Documents and from a server alike. Anything else is ignored.
public let audioFileExtensions: Set<String> = ["flac", "m4a"]

/// An album's identity in the library: `Track.albumKey`, album artist (else artist) + title, lowercased (plan D14).
public typealias AlbumID = String

/// A source's ID in the library (`source.id`): Documents, or a server.
public typealias SourceID = Int64

/// A folder of one source. The same path in two sources is two folders.
public struct Folder: Hashable, Codable, Sendable {
    public var sourceID: SourceID
    /// Relative to the source's top, "/"-separated; "" is the top.
    public var path: String

    public init(sourceID: SourceID, path: String) {
        self.sourceID = sourceID
        self.path = path
    }

    /// The last part of the path; "" for the top.
    public var name: String { path.split(separator: "/").last.map(String.init) ?? "" }

    /// The folder `name` directly inside this one.
    public func appending(_ name: String) -> Folder {
        Folder(sourceID: sourceID, path: path.isEmpty ? name : "\(path)/\(name)")
    }
}

/// Where a playlist's tracks come from (plan D10).
public enum PlaylistSource: Codable, Hashable, Sendable {
    /// Tracks under a folder of one source (and its subfolders, per `PlaybackRules.includeSubfolders`).
    case folder(sourceID: SourceID, path: String)
    /// An album, treated as an implicit playlist.
    case album(id: AlbumID)
    /// Hand-picked tracks, in the order given (Phase 5). The ID is made when it's created, so two playlists with the
    /// same name are two playlists.
    case custom(id: UUID)
    /// The 100 tracks played most over a period, most played first (plan D23): one playlist per period, each with its
    /// own rules and queue.
    case mostPlayed(period: PlayPeriod)
}

/// How far back Most Played counts plays (plan D23): rolling windows, so a week doesn't start empty each Monday.
public enum PlayPeriod: String, Codable, CaseIterable, Sendable {
    case week, month, allTime

    /// "Last 7 Days"
    public var title: String {
        switch self {
        case .week: "Last 7 Days"
        case .month: "Last 30 Days"
        case .allTime: "All Time"
        }
    }

    /// The first moment counted, `now` minus 7 or 30 days; nil for all time.
    public func start(now: Date) -> Date? {
        switch self {
        case .week: now.addingTimeInterval(-7 * 86_400)
        case .month: now.addingTimeInterval(-30 * 86_400)
        case .allTime: nil
        }
    }
}

extension PlaylistSource {
    /// The playlist of `folder`.
    public static func folder(_ folder: Folder) -> PlaylistSource {
        .folder(sourceID: folder.sourceID, path: folder.path)
    }

    /// Whether it's an album's playlist.
    public var isAlbum: Bool {
        if case .album = self { true } else { false }
    }

    /// The folder, for a folder playlist.
    public var asFolder: Folder? {
        guard case .folder(let sourceID, let path) = self else { return nil }
        return Folder(sourceID: sourceID, path: path)
    }
}

public enum RepeatMode: String, Codable, Sendable {
    case off, all, one

    /// The mode a repeat button steps to: off, all, one, then off again.
    public var cycled: RepeatMode {
        switch self {
        case .off: .all
        case .all: .one
        case .one: .off
        }
    }
}

/// What happens when you come back to a playlist.
public enum ReturnBehavior: String, Codable, Sendable {
    /// Same order, same track, same second.
    case resume
    /// A new cycle: reshuffled when shuffle is on (never starting with the last track played), else from the top.
    case newCycle
}

/// Per-playlist playback rules (plan D10).
public struct PlaybackRules: Codable, Equatable, Sendable {
    public var shuffle: Bool
    public var repeatMode: RepeatMode
    public var onReturn: ReturnBehavior
    /// Folder playlists only: also play the tracks in subfolders, so a playlist on an artist folder plays every album.
    public var includeSubfolders: Bool
    /// With shuffle: each new order favors the tracks played least (Phase 10), still every track once per cycle.
    public var leastPlayedFirst: Bool

    public init(
        shuffle: Bool = false,
        repeatMode: RepeatMode = .off,
        onReturn: ReturnBehavior = .resume,
        includeSubfolders: Bool = true,
        leastPlayedFirst: Bool = false
    ) {
        self.shuffle = shuffle
        self.repeatMode = repeatMode
        self.onReturn = onReturn
        self.includeSubfolders = includeSubfolders
        self.leastPlayedFirst = leastPlayedFirst
    }

    /// Rules saved before a rule existed read it as its default.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let defaults = PlaybackRules()
        shuffle = try container.decode(Bool.self, forKey: .shuffle)
        repeatMode = try container.decode(RepeatMode.self, forKey: .repeatMode)
        onReturn = try container.decode(ReturnBehavior.self, forKey: .onReturn)
        includeSubfolders = try container.decode(Bool.self, forKey: .includeSubfolders)
        leastPlayedFirst =
            try container.decodeIfPresent(Bool.self, forKey: .leastPlayedFirst) ?? defaults.leastPlayedFirst
    }
}
