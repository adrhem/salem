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
    /// What `folder` holds ("" for the top) in Documents. Async: the read runs off the main thread.
    // ponytail: reads every path and track row under the folder on each call (tags JSON included), then groups in
    // Swift. Fine for one folder at a time; the 20,000-track check in Phase 3 decides whether folders need a table
    // or a narrower query.
    public func contents(of folder: String) async throws -> FolderContents {
        // Paths under "A/B" sort between "A/B/" and "A/B0": "0" is the character right after "/". A range on the
        // (sourceID, path) key uses its index; a prefix test with substr or LIKE would scan every row.
        let (low, high) = folder.isEmpty ? ("", "\u{10FFFF}") : (folder + "/", folder + "0")
        let prefix = folder.isEmpty ? "" : folder + "/"
        let rows = try await writer.read { db in
            try Row.fetchAll(
                db,
                sql: """
                    SELECT syncEntry.path, track.* FROM syncEntry JOIN track ON track.blobID = syncEntry.blobID
                    WHERE syncEntry.sourceID IN (SELECT id FROM source WHERE kind = 'documents')
                      AND syncEntry.path >= ? AND syncEntry.path < ?
                    ORDER BY syncEntry.path
                    """, arguments: [low, high]
            ).map { row in (path: row["path"] as String, track: try Track(row: row)) }
        }
        var contents = FolderContents()
        var folders = Set<String>()
        var seen = Set<TrackID>()
        for (path, track) in rows {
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
