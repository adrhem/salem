import Foundation
import GRDB
import SalemCore

/// A folder as the browser shows it: its subfolders, its own tracks, and its playlist (plan D10).
public struct FolderContents: Sendable {
    /// Names of the folders directly inside, sorted.
    public var folders: [String] = []
    /// The tracks directly inside, by path.
    public var tracks: [Entry] = []
    /// Every track under the folder, subfolders included, in path order, each once: a file stored in two subfolders
    /// is one track (D8).
    public var playlist: [TrackID] = []

    /// An empty folder.
    public init() {}

    public struct Entry: Sendable, Identifiable {
        public var path: String
        public var track: Track
        public var id: String { path }

        /// The title tag, else the file name without its extension.
        public var title: String {
            track.title ?? URL(filePath: path).deletingPathExtension().lastPathComponent
        }
    }
}

extension LibraryDatabase {
    /// What `folder` holds ("" for the top), from every path in the library.
    // ponytail: reads every path under the folder on each call (one indexed query, then grouped in Swift), and ignores
    // which source a path comes from (only Documents exists until Phase 4). Fine for one folder at a time; the
    // 20,000-track check in Phase 3 decides whether folders need a table.
    public func contents(of folder: String) throws -> FolderContents {
        let prefix = folder.isEmpty ? "" : folder + "/"
        let rows = try writer.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT syncEntry.path, track.* FROM syncEntry JOIN track ON track.blobID = syncEntry.blobID
                    WHERE substr(syncEntry.path, 1, length(?)) = ? ORDER BY syncEntry.path
                    """, arguments: [prefix, prefix])
        }
        var contents = FolderContents()
        var folders = Set<String>()
        var seen = Set<TrackID>()
        for row in rows {
            let path: String = row["path"]
            let track = try Track(row: row)
            let rest = path.dropFirst(prefix.count)
            if let slash = rest.firstIndex(of: "/") {
                folders.insert(String(rest[..<slash]))
            } else {
                contents.tracks.append(.init(path: path, track: track))
            }
            if seen.insert(track.blobID).inserted {
                contents.playlist.append(track.blobID)
            }
        }
        contents.folders = folders.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return contents
    }
}
