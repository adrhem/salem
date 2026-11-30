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

    /// The folder's playlist, in path order: `playlist`, or only the folder's own tracks without subfolders
    /// (`PlaybackRules.includeSubfolders`, plan D10).
    public func trackIDs(includeSubfolders: Bool) -> [TrackID] {
        guard !includeSubfolders else { return playlist }
        var seen = Set<TrackID>()
        return tracks.map(\.track.blobID).filter { seen.insert($0).inserted }
    }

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
    ///
    /// Everything under the folder is read as paths and blob IDs only; whole tracks only for the folder's own files.
    /// Decoding a `Track` (its tags JSON included) for each of 20,000 paths took the top folder ~0.5 s (`make bench`).
    public func contents(of folder: String) async throws -> FolderContents {
        let (low, high) = Self.pathRange(under: folder)
        let prefix = folder.isEmpty ? "" : folder + "/"
        let documents = Self.inDocuments
        return try await writer.read { db in
            var contents = FolderContents()
            var folders = Set<String>()
            var seen = Set<TrackID>()
            let entries = try Row.fetchCursor(
                db,
                sql: """
                    SELECT path, blobID FROM syncEntry WHERE \(documents) AND path >= ? AND path < ? ORDER BY path
                    """, arguments: [low, high])
            while let row = try entries.next() {
                let (path, blobID): (String, TrackID) = (row[0], row[1])
                let rest = path.dropFirst(prefix.count)
                if let slash = rest.firstIndex(of: "/") { folders.insert(String(rest[..<slash])) }
                if seen.insert(blobID).inserted { contents.playlist.append(blobID) }
            }
            // The folder's own files: no "/" after the prefix. SQLite's substr counts Unicode scalars, not
            // Swift Characters: they differ for a decomposed "é" (e + combining accent).
            contents.tracks = try Row.fetchAll(
                db,
                sql: """
                    SELECT syncEntry.path, track.* FROM syncEntry JOIN track ON track.blobID = syncEntry.blobID
                    WHERE \(documents) AND path >= ? AND path < ? AND instr(substr(path, ?), '/') = 0
                    ORDER BY path
                    """, arguments: [low, high, prefix.unicodeScalars.count + 1]
            ).map { FolderContents.Entry(path: $0["path"], track: try Track(row: $0)) }
            contents.folders = folders.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            return contents
        }
    }

    /// The `syncEntry.path` bounds of everything under `folder`. Paths under "A/B" sort between "A/B/" and "A/B0":
    /// "0" is the character right after "/". A range on the (sourceID, path) key uses its index; a prefix test with
    /// substr or LIKE would scan every row.
    static func pathRange(under folder: String) -> (low: String, high: String) {
        folder.isEmpty ? ("", "\u{10FFFF}") : (folder + "/", folder + "0")
    }

    /// SQL: the `syncEntry` row is in Documents (the only source until sync, Phase 4).
    static let inDocuments = "syncEntry.sourceID IN (SELECT id FROM source WHERE kind = 'documents')"
}
