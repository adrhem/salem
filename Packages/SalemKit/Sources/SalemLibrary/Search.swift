import Foundation
import GRDB
import SalemCore

/// What a search finds (plan D4).
public struct SearchResults: Sendable {
    /// Album artists (else artists) whose name matches, by name.
    public var artists: [Artist] = []
    /// Albums whose title or artists match.
    public var albums: [Album] = []
    /// Tracks matching on any field, best match first.
    public var tracks: [Track] = []

    public init() {}
}

extension LibraryDatabase {
    /// Searches as the user types: every word of `text` is a word prefix ("dark si" finds "The Dark Side"), in any
    /// field, ignoring case and accents. At most `limit` of each kind: a one-letter search matches most of the
    /// library, and decoding every match would stall it (`make bench`). With `downloadedOnly`, only what's on this
    /// device (plan D35).
    public func search(_ text: String, limit: Int = 100, downloadedOnly: Bool = false) async throws -> SearchResults {
        let downloaded = Track.downloaded(downloadedOnly)
        // Built from the words SQLite finds in `text`, so quotes, "*" or "AND" typed by the user are only words.
        guard let pattern = FTS5Pattern(matchingAllPrefixesIn: text)?.rawPattern else { return SearchResults() }
        return try await writer.read { db in
            var results = SearchResults()
            // A match on the song title alone doesn't list its album.
            results.albums = try Album.fetchAll(
                db,
                sql: Album.sql(
                    where: """
                        albumKey IN (SELECT albumKey FROM track JOIN trackFTS ON trackFTS.rowid = track.rowid
                          WHERE trackFTS MATCH '{album albumArtist artist} : (' || ? || ')') AND \(downloaded)
                        """) + " LIMIT ?", arguments: [pattern, limit])
            // Grouped as albums are (plan D14), so an artist is the one on the album. A track's own artist can match
            // on a compilation ("Various"): the name check drops those groups.
            results.artists = try Artist.fetchAll(
                db,
                sql: """
                    SELECT substr(albumKey, 1, instr(albumKey, char(31)) - 1) AS id,
                      coalesce(min(albumArtist), min(artist)) AS name, count(DISTINCT albumKey) AS albumCount,
                      min(artworkID) AS artworkID
                    FROM track WHERE albumKey IS NOT NULL AND \(Track.formsAlbum) AND \(downloaded) AND rowid IN (
                      SELECT rowid FROM trackFTS WHERE trackFTS MATCH '{albumArtist artist} : (' || ? || ')')
                    GROUP BY id
                    """, arguments: [pattern]
            ).filter { $0.name.matchesSearch(text) }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                .prefix(limit).map(\.self)
            results.tracks = try Track.fetchAll(
                db,
                sql: """
                    SELECT track.* FROM track JOIN trackFTS ON trackFTS.rowid = track.rowid
                    WHERE trackFTS MATCH ? AND \(Track.inLibrary) AND \(downloaded) ORDER BY trackFTS.rank LIMIT ?
                    """, arguments: [pattern, limit])
            return results
        }
    }
}

/// An artist: the album artist (else the artist) of one or more albums, the first half of `Track.albumKey`.
public struct Artist: Decodable, Identifiable, Hashable, Sendable, FetchableRecord {
    /// Lowercased and trimmed, as in `Track.albumKey`.
    public var id: String
    public var name: String
    public var albumCount: Int
    /// One of its albums' covers.
    public var artworkID: String?
}

extension LibraryDatabase {
    /// Every artist with an album (plan D14), by name: the Artists shelf. Albums without an artist tag have none.
    /// With `downloadedOnly`, of the tracks on this device (plan D35).
    public func artists(downloadedOnly: Bool = false) async throws -> [Artist] {
        try await writer.read { db in
            try Artist.fetchAll(
                db,
                sql: """
                    SELECT substr(albumKey, 1, instr(albumKey, char(31)) - 1) AS id,
                      coalesce(min(albumArtist), min(artist)) AS name, count(DISTINCT albumKey) AS albumCount,
                      min(artworkID) AS artworkID
                    FROM track WHERE albumKey IS NOT NULL AND \(Track.formsAlbum) AND \(Track.downloaded(downloadedOnly))
                    GROUP BY id HAVING id != '' ORDER BY name COLLATE swiftLocalizedStandardCompare
                    """)
        }
    }

    /// An artist's albums, by title: those whose `Track.albumKey` starts with `artist`'s id. With `downloadedOnly`, of
    /// the tracks on this device (plan D35).
    public func albums(by artist: Artist, downloadedOnly: Bool = false) async throws -> [Album] {
        // A range on the indexed key: every key of the artist sorts between "<id>\u{1F}" and "<id>\u{20}".
        try await writer.read { db in
            try Album.fetchAll(
                db, sql: Album.sql(where: "albumKey >= ? AND albumKey < ? AND \(Track.downloaded(downloadedOnly))"),
                arguments: [artist.id + "\u{1F}", artist.id + "\u{20}"])
        }
    }

    /// The artist of the album `id` (the first half of its key), nil when the album has no artist tag or is gone.
    public func artist(of id: AlbumID) async throws -> Artist? {
        guard let end = id.firstIndex(of: "\u{1F}"), end != id.startIndex else { return nil }
        let artist = String(id[..<end])
        return try await writer.read { db in
            try Artist.fetchOne(
                db,
                sql: """
                    SELECT ? AS id, coalesce(min(albumArtist), min(artist)) AS name,
                      count(DISTINCT albumKey) AS albumCount, min(artworkID) AS artworkID
                    FROM track WHERE albumKey >= ? AND albumKey < ? AND \(Track.formsAlbum) HAVING count(*) > 0
                    """, arguments: [artist, artist + "\u{1F}", artist + "\u{20}"])
        }
    }

    /// Every folder of every source ("Artist", "Artist/Album"), by path, then source: what search matches folder names
    /// against. One pass over the paths; the app keeps the result until the library changes. With `downloadedOnly`,
    /// those holding a track on this device (plan D35).
    public func allFolders(downloadedOnly: Bool = false) async throws -> [Folder] {
        try await writer.read { db in
            var folders = Set<Folder>()
            let rows = try Row.fetchCursor(
                db,
                sql: """
                    SELECT sourceID, path FROM syncEntry
                    WHERE sourceID NOT IN \(Source.openedIDs) AND \(Track.downloaded(downloadedOnly, in: "syncEntry"))
                    """)
            while let row = try rows.next() {
                let (sourceID, path): (SourceID, String) = (row[0], row[1])
                var end = path.lastIndex(of: "/")
                while let slash = end, folders.insert(Folder(sourceID: sourceID, path: String(path[..<slash]))).inserted
                {
                    end = path[..<slash].lastIndex(of: "/")
                }
            }
            return folders.sorted { ($0.path, $0.sourceID) < ($1.path, $1.sourceID) }
        }
    }
}

extension Track {
    /// Whether `query` finds this track on a playlist's screen: every word starts a word of its title (`title`, the
    /// one shown, when given), artist, album or `extra` (a folder's subfolder). A blank query finds every track.
    public func isFound(by query: String, title shown: String? = nil, extra: String? = nil) -> Bool {
        query.allSatisfy(\.isWhitespace)
            || [shown ?? title, artist, album, extra].compactMap(\.self).joined(separator: " ").matchesSearch(query)
    }
}

extension String {
    /// Whether every word of `query` starts a word of this string, ignoring case and accents: what `search` does
    /// with FTS5, for names outside its index (folders, playlists).
    ///
    /// ponytail: folds and splits this string on every call, ~60 ms over a 20,000-track folder per keystroke (split by
    /// `Character`, it was 100). Next step: fold each track's words once, when its screen loads.
    public func matchesSearch(_ query: String) -> Bool {
        let separators = CharacterSet.alphanumerics.inverted
        func words(_ text: String) -> [Substring.UnicodeScalarView] {
            text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil).unicodeScalars
                .split(whereSeparator: separators.contains)
        }
        let own = words(self)
        let wanted = words(query)
        return !wanted.isEmpty && wanted.allSatisfy { word in own.contains { $0.starts(with: word) } }
    }
}
