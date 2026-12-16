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
        FROM track WHERE albumKey IS NOT NULL AND \(Track.formsAlbum) AND (\(filter))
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
        // Never played sums to NULL, which DESC puts last. Every device's plays (plan D31), each table through its
        // index: the `everyTrackPlay` view, grouped, would be built again for every track.
        case .plays:
            """
            sum(nullif(coalesce((SELECT count FROM trackPlay AS t WHERE t.blobID = track.blobID), 0)
              + coalesce((SELECT sum(count) FROM devicePlay AS d WHERE d.blobID = track.blobID), 0), 0)) DESC,
            \(artist), \(title)
            """
        }
    }
}

extension Track {
    /// SQL over `track`: whether it's part of its album (plan D19). Not when every copy of it is under a folder hidden
    /// from albums: a playlist kept as a folder doesn't make an album of each song in it, and a song also stored
    /// under its album's folder stays in that album. A file opened only to play (plan D33) is hidden as well.
    static let formsAlbum: String = {
        let hidden = """
            (e.sourceID IN \(Source.openedIDs) OR EXISTS (SELECT 1 FROM hiddenFromAlbums h WHERE h.sourceID = e.sourceID
              AND (h.path = '' OR substr(e.path, 1, length(h.path) + 1) = h.path || '/')))
            """
        return "EXISTS (SELECT 1 FROM syncEntry e WHERE e.blobID = track.blobID AND NOT \(hidden))"
    }()

    /// SQL over `track`: whether it's in the library, not only a file opened to play (plan D33).
    static let inLibrary =
        "EXISTS (SELECT 1 FROM syncEntry e WHERE e.blobID = track.blobID AND e.sourceID NOT IN \(Source.openedIDs))"

    /// SQL over `table`, which has a `blobID`: with Downloaded Only, whether its file is on this device (plan D35);
    /// cached ones count, as they play offline too. Always true without it.
    static func downloaded(_ only: Bool, in table: String = "track") -> String {
        only ? "EXISTS (SELECT 1 FROM blob WHERE blob.id = \(table).blobID AND blob.stored)" : "TRUE"
    }
}

extension LibraryDatabase {
    /// The folders hidden from albums (plan D19); their subfolders are too.
    public func foldersHiddenFromAlbums() async throws -> Set<Folder> {
        try await writer.read { db in
            Set(
                try Row.fetchAll(db, sql: "SELECT sourceID, path FROM hiddenFromAlbums").map {
                    Folder(sourceID: $0["sourceID"], path: $0["path"])
                })
        }
    }

    /// Hides `folder` and its subfolders from albums, or shows them again. A subfolder hidden on its own before is
    /// shown again either way: hidden, it's covered by `folder`; shown, it goes with it.
    public func setHiddenFromAlbums(_ folder: Folder, _ hidden: Bool) async throws {
        try await writer.write { db in
            // Each folder shown again leaves a tombstone, so other devices show it too (plan D31).
            let shown = try String.fetchAll(
                db,
                sql: """
                    DELETE FROM hiddenFromAlbums WHERE sourceID = ?
                      AND (path = ? OR ? = '' OR substr(path, 1, length(?) + 1) = ? || '/')
                    RETURNING path
                    """, arguments: [folder.sourceID, folder.path, folder.path, folder.path, folder.path])
            let source = try String.fetchOne(
                db, sql: "SELECT sharedID FROM source WHERE id = ?", arguments: [folder.sourceID])
            for path in shown where !(hidden && path == folder.path) {
                if let source { try Self.bury("hidden", "\(source)/\(path)", db) }
            }
            if hidden {
                try db.execute(
                    sql: "INSERT INTO hiddenFromAlbums (sourceID, path) VALUES (?, ?)",
                    arguments: [folder.sourceID, folder.path])
                try Self.stamp(
                    "hiddenFromAlbums", where: "sourceID = ? AND path = ?", [folder.sourceID, folder.path], db)
            }
        }
    }

    /// Every album, by artist then title unless `order` says otherwise; with `downloadedOnly`, of the tracks on this
    /// device (plan D35).
    public func albums(_ order: AlbumOrder = .artist, downloadedOnly: Bool = false) async throws -> [Album] {
        try await writer.read {
            try Album.fetchAll($0, sql: Album.sql(where: Track.downloaded(downloadedOnly), order: order))
        }
    }

    /// An album's tracks in disc and track order, tracks without a number last: its playlist, `.album(id:)`
    /// (plan D10).
    public func tracks(of album: AlbumID) async throws -> [Track] {
        try await writer.read { db in
            try Track.fetchAll(
                db,
                sql: """
                    SELECT * FROM track WHERE albumKey = ? AND \(Track.formsAlbum)
                    ORDER BY coalesce(discNumber, 1), trackNumber IS NULL, trackNumber,
                      title COLLATE swiftLocalizedStandardCompare
                    """, arguments: [album])
        }
    }
}
