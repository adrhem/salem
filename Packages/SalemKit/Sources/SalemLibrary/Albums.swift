import GRDB
import SalemCore

/// An album as the library shows it: the tracks that share a `Track.albumKey` (plan D14). Derived with a query,
/// never stored. Tracks are per blob, so a song stored in two folders counts once.
public struct Album: Decodable, Identifiable, Equatable, Sendable, FetchableRecord {
    public var id: AlbumID
    public var title: String
    /// The album artist, else the tracks' artist; nil when neither tag is there.
    public var artist: String?
    /// The earliest year among its tracks.
    public var year: Int?
    public var trackCount: Int
    /// Seconds.
    public var duration: Double
    /// One of its tracks' covers.
    public var artworkID: String?

    // The query's column names: see `albums()`.
    private enum CodingKeys: String, CodingKey {
        case id
        case title = "albumTitle"
        case artist = "albumArtistOrArtist"
        case year, trackCount, duration, artworkID
    }

    /// The albums of the tracks `filter` (SQL over `track`) keeps, in `order`.
    static func sql(where filter: String = "TRUE", order: AlbumOrder = .artist) -> String {
        // The aggregates are named unlike any track column (albumTitle, not title): with the same name, ORDER BY
        // could sort by the column of an arbitrary row in each group instead.
        """
        SELECT albumKey AS id, min(album) AS albumTitle, coalesce(min(albumArtist), min(artist)) AS albumArtistOrArtist,
          min(year) AS year, count(*) AS trackCount, sum(duration) AS duration, min(artworkID) AS artworkID
        FROM track WHERE albumKey IS NOT NULL AND (\(filter))
        GROUP BY albumKey
        ORDER BY \(order.sql)
        """
    }
}

/// How the albums shelf is sorted. Within one artist, albums go by title; within one title, by artist; with as many
/// plays, by artist.
public enum AlbumOrder: String, CaseIterable, Sendable {
    case artist, artistDescending, title, titleDescending
    /// The plays of all its tracks, the most first; albums never played last.
    case plays

    var sql: String {
        let artist = "albumArtistOrArtist COLLATE swiftLocalizedStandardCompare"
        let title = "albumTitle COLLATE swiftLocalizedStandardCompare"
        return switch self {
        case .artist: "\(artist), \(title)"
        case .artistDescending: "\(artist) DESC, \(title)"
        case .title: "\(title), \(artist)"
        case .titleDescending: "\(title) DESC, \(artist)"
        // Never played sums to NULL, which DESC puts last.
        case .plays:
            "sum((SELECT count FROM trackPlay WHERE trackPlay.blobID = track.blobID)) DESC, \(artist), \(title)"
        }
    }
}

extension LibraryDatabase {
    /// Every album, by artist then title unless `order` says otherwise.
    public func albums(_ order: AlbumOrder = .artist) async throws -> [Album] {
        try await writer.read { try Album.fetchAll($0, sql: Album.sql(order: order)) }
    }

    /// An album's tracks in disc and track order, tracks without a number last: its playlist, `.album(id:)`
    /// (plan D10).
    public func tracks(of album: AlbumID) async throws -> [Track] {
        try await writer.read { db in
            try Track.fetchAll(
                db,
                sql: """
                    SELECT * FROM track WHERE albumKey = ?
                    ORDER BY coalesce(discNumber, 1), trackNumber IS NULL, trackNumber,
                      title COLLATE swiftLocalizedStandardCompare
                    """, arguments: [album])
        }
    }
}
