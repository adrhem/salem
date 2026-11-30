import Foundation
import GRDB
import SalemCore

extension LibraryDatabase {
    /// Fills an empty database with a made-up library of `count` tracks, for performance checks (`make bench`,
    /// `make run-synthetic`). Rows only, no audio or cover files. The same seed always gives the same library.
    /// Does nothing when the database already has a source.
    ///
    /// The shape follows a real library in Documents: `Artist/Year - Album/NN Title.flac` (about 4 albums per
    /// artist, 6–19 tracks each), one album in ten split into `Disc 1` and `Disc 2` folders, one in twenty under
    /// `Various Artists`, three in ten without an album artist tag, and every hundredth track also copied into
    /// `Favorites` (the same blob, plan D8). Names mix in accented words, for diacritic-insensitive search.
    public func fillSynthetic(tracks count: Int = 20_000, seed: UInt64 = 1) throws {
        try writer.write { db in
            guard try Source.fetchCount(db) == 0 else { return }
            var source = Source(kind: .documents, name: "Documents")
            try source.insert(db)
            let sourceID = source.id!

            var rng = SplitMix64(seed: seed)
            let words = [
                "Amber", "Ash", "Ballad", "Blue", "Cielo", "Corazón", "Coral", "Dawn", "Drift", "Échos", "Ember",
                "Fjord", "Glass", "Grove", "Harbor", "Hollow", "Île", "Iron", "Jade", "Kōan", "Lantern", "Lumen",
                "Mañana", "Meadow", "Neon", "North", "Orbit", "Pálido", "Paper", "Quartz", "Rain", "River", "Salt",
                "Søren", "Static", "Tide", "Über", "Velvet", "Winter", "Wire", "Yonder", "Zéphyr",
            ]
            let genres = ["Rock", "Jazz", "Electronic", "Folk", "Classical", "Hip-Hop", "Ambient", "Pop"]
            func name(_ length: ClosedRange<Int>) -> String {
                (0..<Int.random(in: length, using: &rng)).map { _ in words.randomElement(using: &rng)! }
                    .joined(separator: " ")
            }
            func hex(_ words: Int) -> String {
                (0..<words).map { _ in String(format: "%016llx", rng.next()) }.joined()
            }
            /// A name not in `taken`, then added to it: two albums in one folder would collide on their paths.
            func unique(_ taken: inout Set<String>, _ make: () -> String) -> String {
                var candidate = make()
                while !taken.insert(candidate).inserted { candidate = make() }
                return candidate
            }

            var artists = Set<String>()
            var artistOrder: [String] = []  // a Set's order differs between instances: not reproducible
            var folders = Set<String>()
            var artist = ""
            var made = 0
            var album = 0
            while made < count {
                defer { album += 1 }
                if album % 4 == 0 {
                    artist = unique(&artists) { name(1...3) }
                    artistOrder.append(artist)
                }
                let compilation = album % 20 == 19
                let year = Int.random(in: 1960...2025, using: &rng)
                var title = ""
                let folder = unique(&folders) {
                    title = name(1...4)
                    return compilation ? "Various Artists/\(title)" : "\(artist)/\(year) - \(title)"
                }
                let albumArtist: String? =
                    compilation ? "Various Artists" : (Int.random(in: 0..<10, using: &rng) < 3 ? nil : artist)
                let discs = Int.random(in: 0..<10, using: &rng) == 0 ? 2 : 1
                let size = min(Int.random(in: 6...19, using: &rng), count - made)
                let perDisc = (size + discs - 1) / discs
                let genre = genres.randomElement(using: &rng)!
                let albumGain = String(format: "%.2f dB", Double.random(in: -12 ... -2, using: &rng))
                let musicBrainzAlbum = hex(2)
                let artworkFile = hex(4) + ".jpg"

                for index in 0..<size {
                    let disc = index / perDisc + 1
                    let number = index % perDisc + 1
                    let trackTitle = name(1...4)
                    let trackArtist = compilation ? artistOrder.randomElement(using: &rng)! : artist
                    let isFLAC = Int.random(in: 0..<10, using: &rng) < 7
                    let blob = Blob(
                        id: hex(4), size: Int64.random(in: 15_000_000...60_000_000, using: &rng), fileExtension: "m4a")
                    var tags: [String: [String]] = [
                        "TITLE": [trackTitle], "ARTIST": [trackArtist], "ALBUM": [title],
                        "TRACKNUMBER": ["\(number)"], "DISCNUMBER": ["\(disc)"], "DATE": ["\(year)"], "GENRE": [genre],
                        "REPLAYGAIN_TRACK_GAIN": [
                            String(format: "%.2f dB", Double.random(in: -12 ... -2, using: &rng))
                        ],
                        "REPLAYGAIN_ALBUM_GAIN": [albumGain],
                        "MUSICBRAINZ_TRACKID": [hex(2)], "MUSICBRAINZ_ALBUMID": [musicBrainzAlbum],
                    ]
                    tags["ALBUMARTIST"] = albumArtist.map { [$0] }
                    try blob.insert(db)
                    try Track(
                        blobID: blob.id, title: trackTitle, artist: trackArtist, albumArtist: albumArtist, album: title,
                        discNumber: disc, trackNumber: number, year: year,
                        duration: Double.random(in: 120...480, using: &rng), tags: tags, artworkFile: artworkFile
                    ).insert(db)

                    let file = String(format: "%02d ", number) + trackTitle + (isFLAC ? ".flac" : ".m4a")
                    var paths = [discs > 1 ? "\(folder)/Disc \(disc)/\(file)" : "\(folder)/\(file)"]
                    if made % 100 == 0 { paths.append("Favorites/\(made) \(file)") }
                    for path in paths {
                        try SyncEntry(
                            sourceID: sourceID, path: path, size: blob.size,
                            modified: Date(timeIntervalSinceReferenceDate: 700_000_000 + Double(made)), blobID: blob.id
                        ).insert(db)
                    }
                    made += 1
                }
            }
        }
    }
}
