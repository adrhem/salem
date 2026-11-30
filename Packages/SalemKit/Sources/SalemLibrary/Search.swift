import GRDB

/// What a search finds (plan D4).
public struct SearchResults: Sendable {
    /// Albums whose title or artists match.
    public var albums: [Album] = []
    /// Tracks matching on any field, best match first.
    public var tracks: [Track] = []

    public init() {}
}

extension LibraryDatabase {
    /// Searches as the user types: every word of `text` is a word prefix ("dark si" finds "The Dark Side"), in any
    /// field, ignoring case and accents. At most `limit` tracks: a one-letter search matches most of the library,
    /// and decoding every match would stall it (`make bench`).
    public func search(_ text: String, limit: Int = 100) async throws -> SearchResults {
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
                          WHERE trackFTS MATCH '{album albumArtist artist} : (' || ? || ')')
                        """), arguments: [pattern])
            results.tracks = try Track.fetchAll(
                db,
                sql: """
                    SELECT track.* FROM track JOIN trackFTS ON trackFTS.rowid = track.rowid
                    WHERE trackFTS MATCH ? ORDER BY trackFTS.rank LIMIT ?
                    """, arguments: [pattern, limit])
            return results
        }
    }
}
