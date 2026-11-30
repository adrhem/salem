import AVFoundation

/// What the library keeps from an audio file, the same for every format: its length, its tags under Vorbis
/// comment names (TITLE, ARTIST, TRACKNUMBER, REPLAYGAIN_TRACK_GAIN...), and its front cover.
public struct TrackMetadata: Equatable, Sendable {
    /// Seconds.
    public var duration: Double
    public var tags: [String: [String]]
    /// The cover's encoded image bytes (JPEG, PNG...).
    public var cover: Data?

    public init(duration: Double, tags: [String: [String]] = [:], cover: Data? = nil) {
        self.duration = duration
        self.tags = tags
        self.cover = cover
    }
}

extension TrackMetadata {
    /// From a FLAC file's own metadata. The cover is the front-cover picture, or else the first one.
    public init(flac: FLACMetadata) {
        let front = flac.pictures.first { $0.type == 3 } ?? flac.pictures.first
        self.init(duration: flac.streamInfo.duration, tags: flac.tags, cover: front?.data)
    }

    /// Reads an M4A file (AAC or ALAC) through AVFoundation, mapping iTunes atoms to Vorbis comment names.
    /// Freeform atoms (`----:com.apple.iTunes:<name>`, e.g. ReplayGain from rsgain) keep their name, uppercased.
    public init(m4a url: URL) async throws {
        let asset = AVURLAsset(url: url)
        // A video, or anything else renamed .m4a, is not a track.
        guard try await !asset.loadTracks(withMediaType: .audio).isEmpty else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: url])
        }
        var tags: [String: [String]] = [:]
        var cover: Data?
        for item in try await asset.loadMetadata(for: .iTunesMetadata) {
            guard let identifier = item.identifier?.rawValue else { continue }
            if identifier == "itsk/covr" {
                if cover == nil { cover = try await item.load(.dataValue) }
            } else if let (number, total) = Self.numberAndTotal[identifier] {
                // Binary: 2 reserved bytes, the number and the total as 16-bit big-endian, then padding.
                guard let data = try await item.load(.dataValue), data.count >= 6 else { continue }
                let bytes = Array(data)
                for (key, value) in [
                    (number, Int(bytes[2]) << 8 | Int(bytes[3])), (total, Int(bytes[4]) << 8 | Int(bytes[5])),
                ]
                where value > 0 {
                    tags[key, default: []].append(String(value))
                }
            } else if let key = Self.vorbisNames[identifier] ?? Self.freeformName(identifier),
                let value = try await item.load(.stringValue)
            {
                tags[key, default: []].append(value)
            }
        }
        self.init(duration: try await asset.load(.duration).seconds, tags: tags, cover: cover)
    }

    /// iTunes atoms (as AVFoundation identifiers) and their usual Vorbis comment names.
    private static let vorbisNames = [
        "itsk/%A9nam": "TITLE", "itsk/%A9ART": "ARTIST", "itsk/aART": "ALBUMARTIST", "itsk/%A9alb": "ALBUM",
        "itsk/%A9day": "DATE", "itsk/%A9gen": "GENRE", "itsk/%A9wrt": "COMPOSER", "itsk/%A9cmt": "COMMENT",
        "itsk/%A9grp": "GROUPING", "itsk/%A9lyr": "LYRICS", "itsk/cprt": "COPYRIGHT", "itsk/isrc": "ISRC",
    ]

    private static let numberAndTotal = [
        "itsk/trkn": ("TRACKNUMBER", "TRACKTOTAL"), "itsk/disk": ("DISCNUMBER", "DISCTOTAL"),
    ]

    /// AVFoundation joins a freeform atom's mean and name with a dot:
    /// "itlk/com.apple.iTunes.replaygain_track_gain" → "REPLAYGAIN_TRACK_GAIN". Other means keep their prefix.
    private static func freeformName(_ identifier: String) -> String? {
        guard identifier.hasPrefix("itlk/") else { return nil }
        let name = identifier.dropFirst("itlk/".count)
        let iTunes = "com.apple.iTunes."
        return (name.hasPrefix(iTunes) ? name.dropFirst(iTunes.count) : name).uppercased()
    }
}

extension Track {
    /// The columns the app sorts and shows, taken from the tags; every tag is kept in `tags` as well.
    public init(blobID: String, metadata: TrackMetadata, artworkFile: String?) {
        let tags = metadata.tags
        // "4/10" → 4; "1973-03-01" → 1973.
        func number(_ key: String) -> Int? {
            tags[key]?.first.flatMap { Int($0.prefix { $0.isNumber }) }
        }
        self.init(
            blobID: blobID,
            title: tags["TITLE"]?.first,
            artist: tags["ARTIST"]?.joined(separator: ", "),
            albumArtist: tags["ALBUMARTIST"]?.joined(separator: ", "),
            album: tags["ALBUM"]?.first,
            discNumber: number("DISCNUMBER"),
            trackNumber: number("TRACKNUMBER"),
            year: number("DATE") ?? number("YEAR"),
            duration: metadata.duration,
            tags: tags,
            artworkFile: artworkFile
        )
    }
}
