import AVFoundation

/// What the library keeps from an audio file, the same for every format: its length, its tags under Vorbis
/// comment names (TITLE, ARTIST, TRACKNUMBER, REPLAYGAIN_TRACK_GAIN...), and its front cover.
public struct TrackMetadata: Equatable, Sendable {
    /// Seconds.
    public var duration: Double
    public var tags: [String: [String]]
    /// The cover's encoded image bytes (JPEG, PNG...).
    public var cover: Data?
    /// Nil when the file doesn't say.
    public var format: AudioFormat?

    public init(duration: Double, tags: [String: [String]] = [:], cover: Data? = nil, format: AudioFormat? = nil) {
        self.duration = duration
        self.tags = tags
        self.cover = cover
        self.format = format
    }
}

/// How a track is encoded, as Now Playing shows it: "FLAC · 96 kHz/24-bit".
public struct AudioFormat: Codable, Equatable, Sendable {
    /// "FLAC", "ALAC", "AAC", or the codec's four-character code for anything else.
    public var codec: String
    /// Hertz.
    public var sampleRate: Int
    /// The source's bits per sample; nil for a lossy codec, which has none.
    public var bitDepth: Int?
    public var channels: Int?
    /// The audio's average bits per second, tags and cover left out.
    public var bitrate: Int?
    /// Stored remuxed from FLAC into MP4 (plan D2), not as the original file.
    public var remuxed = false

    public init(
        codec: String, sampleRate: Int, bitDepth: Int?, channels: Int? = nil, bitrate: Int? = nil,
        remuxed: Bool = false
    ) {
        self.codec = codec
        self.sampleRate = sampleRate
        self.bitDepth = bitDepth
        self.channels = channels
        self.bitrate = bitrate
        self.remuxed = remuxed
    }

    /// Whether the codec keeps every sample as it was.
    public var isLossless: Bool { codec == "FLAC" || codec == "ALAC" }

    /// From an MP4 audio track's format description and its data rate in bits per second. ALAC states its source
    /// bit depth in its format flags.
    init(_ description: AudioStreamBasicDescription, dataRate: Float) {
        let alacBits: [UInt32: Int] = [
            kAppleLosslessFormatFlag_16BitSourceData: 16, kAppleLosslessFormatFlag_20BitSourceData: 20,
            kAppleLosslessFormatFlag_24BitSourceData: 24, kAppleLosslessFormatFlag_32BitSourceData: 32,
        ]
        let id = description.mFormatID
        let codec =
            switch id {
            case kAudioFormatAppleLossless: "ALAC"
            case kAudioFormatFLAC: "FLAC"
            case kAudioFormatMPEG4AAC, kAudioFormatMPEG4AAC_HE, kAudioFormatMPEG4AAC_HE_V2, kAudioFormatMPEG4AAC_LD,
                kAudioFormatMPEG4AAC_ELD:
                "AAC"
            default:
                String(bytes: withUnsafeBytes(of: id.bigEndian, Array.init), encoding: .ascii)?
                    .trimmingCharacters(in: .whitespaces).uppercased() ?? "?"
            }
        let lossless = id == kAudioFormatAppleLossless || id == kAudioFormatFLAC
        self.init(
            codec: codec, sampleRate: Int(description.mSampleRate),
            bitDepth: lossless ? alacBits[description.mFormatFlags] : nil,
            channels: description.mChannelsPerFrame > 0 ? Int(description.mChannelsPerFrame) : nil,
            bitrate: dataRate > 0 ? Int(dataRate) : nil)
    }
}

extension TrackMetadata {
    /// From a FLAC file's own metadata. The cover is the front-cover picture, or else the first one. With the file's
    /// size, the bitrate: the bytes after the metadata over the length.
    public init(flac: FLACMetadata, fileSize: Int? = nil) {
        let front = flac.pictures.first { $0.type == 3 } ?? flac.pictures.first
        let info = flac.streamInfo
        self.init(
            duration: info.duration, tags: flac.tags, cover: front?.data,
            format: AudioFormat(
                codec: "FLAC", sampleRate: info.sampleRate, bitDepth: info.bitsPerSample, channels: info.channels,
                bitrate: fileSize.flatMap {
                    info.duration > 0 ? Int(Double($0 - flac.audioOffset) * 8 / info.duration) : nil
                },
                remuxed: true))
    }

    /// Reads an M4A file (AAC or ALAC) through AVFoundation, mapping iTunes atoms to Vorbis comment names.
    /// Freeform atoms (`----:com.apple.iTunes:<name>`, e.g. ReplayGain from rsgain) keep their name, uppercased.
    public init(m4a url: URL) async throws {
        let asset = AVURLAsset(url: url)
        // A video, or anything else renamed .m4a, is not a track.
        guard let audio = try await asset.loadTracks(withMediaType: .audio).first else {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSURLErrorKey: url])
        }
        let (descriptions, dataRate) = try await audio.load(.formatDescriptions, .estimatedDataRate)
        let format = descriptions.first?.audioStreamBasicDescription.map { AudioFormat($0, dataRate: dataRate) }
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
        self.init(duration: try await asset.load(.duration).seconds, tags: tags, cover: cover, format: format)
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
    public init(blobID: String, metadata: TrackMetadata, artworkID: String?) {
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
            artworkID: artworkID,
            format: metadata.format
        )
    }
}
