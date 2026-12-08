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
    public var isLossless: Bool { ["FLAC", "ALAC", "WAV", "AIFF"].contains(codec) }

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
    /// A file's tags, cover and format from a few ranges of it, without its audio (plan D25): what the library shows of
    /// a track not downloaded. `read` returns the bytes of a range within `size`; `prefix` bytes are read first.
    public static func reading(
        fileExtension: String, size: Int64, prefix: Int64 = 65_536,
        _ read: (Range<Int64>) async throws -> Data
    ) async throws -> TrackMetadata {
        guard let format = audioFileFormat(fileExtension) else { throw CocoaError(.fileReadUnsupportedScheme) }
        // The size comes from a server's listing: an empty file has no tags, a negative size would be a range that traps.
        guard size > 0 else { throw CocoaError(.fileReadCorruptFile) }
        return try await format.metadata(size: size, prefix: prefix, read: read)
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
