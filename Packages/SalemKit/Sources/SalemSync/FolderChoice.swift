import SalemCore

/// The folders chosen on a server (plan D8.1). A folder inside a chosen one is covered by it: choosing a folder drops
/// the ones chosen inside it, so none is kept twice.
public struct FolderChoice: Equatable, Sendable {
    public private(set) var folders: Set<RemotePath>

    public init(_ folders: some Sequence<RemotePath>) {
        self.folders = Set(folders)
    }

    /// `path` is a chosen folder or inside one ("" is the whole server).
    public func covers(_ path: RemotePath) -> Bool {
        folders.contains { $0.isEmpty || path == $0 || path.hasPrefix($0 + "/") }
    }

    /// Some folder inside `path` is chosen, though `path` itself isn't.
    public func hasChosen(inside path: RemotePath) -> Bool {
        folders.contains { $0.hasPrefix(path + "/") }
    }

    /// Chooses `folder`, or unchooses it if it was chosen.
    public mutating func toggle(_ folder: RemotePath) {
        if folders.remove(folder) == nil {
            folders = folders.filter { !FolderChoice([folder]).covers($0) }
            folders.insert(folder)
        }
    }
}
