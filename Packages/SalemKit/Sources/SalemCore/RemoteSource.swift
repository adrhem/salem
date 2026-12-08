import Foundation

// The contract every sync backend implements (plan D9). It lives in SalemCore so a backend (`SalemSource*`)
// depends on nothing else: it can't reach the database, and it builds and tests without GRDB.

/// A path on a server, relative to the source's root: "/"-separated, percent-decoded, no leading or trailing slash;
/// "" is the root. The same form as `syncEntry.path`.
public typealias RemotePath = String

/// A file or folder on a server, as its listing reports it.
public struct RemoteEntry: Hashable, Sendable {
    public var path: RemotePath
    public var isDirectory: Bool
    /// Bytes; 0 for a folder.
    public var size: Int64
    /// As the server reports it (WebDAV: whole seconds). Only ever compared with what the server said before, never
    /// with a local file's date.
    public var modified: Date
    /// Not every server sends one, and folders usually have none. It tells a change, not the content: it's no hash.
    public var etag: String?

    public init(path: RemotePath, isDirectory: Bool = false, size: Int64, modified: Date, etag: String? = nil) {
        self.path = path
        self.isDirectory = isDirectory
        self.size = size
        self.modified = modified
        self.etag = etag
    }
}

/// A server Salem syncs from (plan D9): one implementation per protocol (`SalemSourceWebDAV`, later SMB). The
/// planner, the runner and the UI don't know which one is underneath.
public protocol RemoteSource: Sendable {
    /// The direct children of the folder at `path`, files and folders, without the folder itself.
    func list(_ path: RemotePath) async throws -> [RemoteEntry]
    /// Downloads the file `entry` describes to `local`, replacing anything there. The whole entry, not only its
    /// path: a backend that keeps finished downloads for later (a background session) must tell one version of a file
    /// from another.
    func download(_ entry: RemoteEntry, to local: URL) async throws
    /// The bytes of `entry` in `range`, offsets into the file within its size: a track's tags and cover come from a
    /// few ranges, without downloading it (plan D25). Returns exactly `range.count` bytes or throws.
    func read(_ entry: RemoteEntry, range: Range<Int64>) async throws -> Data
    /// Stops this server's downloads still running: a cancelled `download` may leave one going on in the background
    /// (to be picked up by the next sync), and a paused or removed server must not go on downloading.
    func stopDownloads() async
}

extension RemoteSource {
    /// A backend whose downloads end with their `download` call has nothing to stop.
    public func stopDownloads() async {}
}

/// Failures every backend reports the same way, so the sync can act on them (plan D8.7). Anything else a backend
/// throws fails only the file or folder at hand.
public enum RemoteSourceError: Error, Equatable {
    /// Wrong user or password: the sync stops and asks for them.
    case unauthorized
    /// No way to the server: no network, an unknown name (away from home), a refused or dropped connection, a timeout.
    case unreachable
}

extension RemoteSourceError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .unauthorized: "Wrong user or password."
        case .unreachable: "Can't reach the server."
        }
    }
}

/// Every file under some folders, and the folders that couldn't be listed.
public struct RemoteListing: Sendable {
    public struct Failure: Sendable {
        public var path: RemotePath
        public var error: any Error

        public init(path: RemotePath, error: any Error) {
            self.path = path
            self.error = error
        }
    }

    public var files: [RemoteEntry] = []
    /// Folders whose listing failed: what's under them is missing from `files`.
    public var failures: [Failure] = []

    /// True when nothing failed: only then may a sync delete what's gone (plan D8.6).
    public var isComplete: Bool { failures.isEmpty }

    public init(files: [RemoteEntry] = [], failures: [Failure] = []) {
        self.files = files
        self.failures = failures
    }
}

extension RemoteSource {
    /// Every file under `roots` (plan D8.2), one folder at a time. A folder that can't be listed goes into `failures`
    /// and the walk goes on. A folder under two selected roots is listed once.
    ///
    /// ponytail: one request per folder, in sequence: a few seconds for a few hundred folders on a LAN. Upgrade: list
    /// several folders at once, or the whole tree in one WebDAV `Depth: infinity` request where the server allows it.
    public func listFiles(under roots: [RemotePath]) async -> RemoteListing {
        var listing = RemoteListing()
        var pending = roots
        var listed = Set<RemotePath>()
        while let folder = pending.popLast() {
            guard listed.insert(folder).inserted else { continue }
            do {
                for entry in try await list(folder) {
                    if entry.isDirectory { pending.append(entry.path) } else { listing.files.append(entry) }
                }
            } catch {
                listing.failures.append(.init(path: folder, error: error))
            }
        }
        return listing
    }
}
