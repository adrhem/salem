// SalemCore: pure logic (models, playlist rules, queue and shuffle engine). Foundation only.

/// A track's identity: the SHA-256 of its file (plan D8), so a file present in two folders is one track.
public typealias TrackID = String

/// File extensions Salem imports, lowercased: from Documents and from a server alike. Anything else is ignored.
public let audioFileExtensions: Set<String> = ["flac", "m4a"]

/// An album's identity in the library: `Track.albumKey`, album artist (else artist) + title, lowercased (plan D14).
public typealias AlbumID = String

/// Where a playlist's tracks come from (plan D10).
public enum PlaylistSource: Codable, Hashable, Sendable {
    /// Tracks under a synced folder (and its subfolders, per `PlaybackRules.includeSubfolders`).
    case folder(path: String)
    /// An album, treated as an implicit playlist.
    case album(id: AlbumID)
    /// Hand-picked tracks (Phase 5).
    case custom
}

public enum RepeatMode: String, Codable, Sendable {
    case off, all, one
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

    public init(
        shuffle: Bool = false,
        repeatMode: RepeatMode = .off,
        onReturn: ReturnBehavior = .resume,
        includeSubfolders: Bool = true
    ) {
        self.shuffle = shuffle
        self.repeatMode = repeatMode
        self.onReturn = onReturn
        self.includeSubfolders = includeSubfolders
    }
}
