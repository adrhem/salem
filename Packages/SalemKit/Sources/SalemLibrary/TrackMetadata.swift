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

    /// A file's tags, cover and format from a few ranges of it, without its audio (plan D25): what the library shows of
    /// a track not downloaded. `read` returns the bytes of a range within `size`; `prefix` bytes are read first.
    ///
    /// A FLAC's metadata blocks come first: its start is read, twice as much each time, until they end. An M4A's
    /// `moov` box may come before or after the audio: the top-level boxes are walked by their headers to it, then it's
    /// read whole and parsed by `init(m4a:)` from a sparse file holding only the start and the `moov`.
    ///
    /// A fragmented M4A (as DASH downloads are) keeps its samples' durations in the fragments along the file, so
    /// AVFoundation would count only those in the start. Its length comes from the `sidx` after the `moov`, the index of
    /// the fragments; without one, it's 0: unknown until the file is downloaded.
    public static func reading(
        fileExtension: String, size: Int64, prefix: Int64 = 65_536,
        _ read: (Range<Int64>) async throws -> Data
    ) async throws -> TrackMetadata {
        var start = Data(try await read(0..<min(prefix, size)))
        switch fileExtension.lowercased() {
        case "flac":
            while true {
                do {
                    return TrackMetadata(flac: try FLACMetadata(start), fileSize: Int(size))
                } catch FLACError.truncated where start.count < size {
                    let end = Int64(start.count)
                    start += try await read(end..<min(end * 2, size))
                }
            }
        case "m4a":
            // The bytes in `range`, from the start when it holds them.
            func bytes(_ range: Range<Int64>) async throws -> Data {
                range.upperBound <= start.count
                    ? start.subdata(in: Int(range.lowerBound)..<Int(range.upperBound)) : Data(try await read(range))
            }
            var offset: Int64 = 0
            var moov: Data?
            while moov == nil, offset + 8 <= size {
                // A box header: a 32-bit size and the type; size 1 means a 64-bit size follows, 0 to the end.
                let header = Array(try await bytes(offset..<min(offset + 16, size)))
                let short = header[0..<4].reduce(Int64(0)) { $0 << 8 | Int64($1) }
                let length =
                    short == 1 && header.count == 16
                    ? header[8..<16].reduce(Int64(0)) { $0 << 8 | Int64($1) }
                    : short == 0 ? size - offset : short
                guard length >= 8, length <= size - offset else { break }  // a corrupt size can't overflow
                if header[4..<8].elementsEqual("moov".utf8) { moov = try await bytes(offset..<offset + length) }
                if moov == nil { offset += length }
            }
            guard let moov else { throw CocoaError(.fileReadCorruptFile) }
            let moovEnd = offset + Int64(moov.count)
            var fragmentedLength: Double?
            if MP4Box.children(of: moov.dropFirst(8)).contains(where: { $0.type == "mvex" }) {
                // The box after the `moov`, if it's an index of the fragments.
                let header = moovEnd + 8 <= size ? Array(try await bytes(moovEnd..<moovEnd + 8)) : []
                let length = header.count == 8 ? header[0..<4].reduce(Int64(0)) { $0 << 8 | Int64($1) } : 0
                if header.count == 8, header[4..<8].elementsEqual("sidx".utf8), length > 8, moovEnd + length <= size {
                    fragmentedLength = MP4Box.indexedLength(sidx: try await bytes(moovEnd..<moovEnd + length)) ?? 0
                } else {
                    fragmentedLength = 0
                }
            }
            let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).m4a")
            defer { try? FileManager.default.removeItem(at: url) }
            FileManager.default.createFile(atPath: url.path, contents: nil)
            let file = try FileHandle(forWritingTo: url)
            defer { try? file.close() }
            try file.truncate(atOffset: UInt64(size))  // sparse: only the bytes written below take space
            try file.seek(toOffset: 0)  // truncating left it at the end
            try file.write(contentsOf: start)
            try file.seek(toOffset: UInt64(offset))
            try file.write(contentsOf: moov)
            try file.synchronize()
            var metadata = try await TrackMetadata(m4a: url)
            if let fragmentedLength { metadata.duration = fragmentedLength }
            return metadata
        default:
            throw CocoaError(.fileReadUnsupportedScheme)
        }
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

/// Reading MP4 boxes: a 32-bit big-endian size (1: a 64-bit one follows the type) and a four-letter type.
enum MP4Box {
    /// The boxes in `data`, a box's body: each one's type and body. Stops at one that doesn't fit.
    static func children(of data: Data) -> [(type: String, body: Data)] {
        var boxes: [(String, Data)] = []
        var at = data.startIndex
        while at + 8 <= data.endIndex {
            let size = Int(uInt(data, at, 4))
            let type = String(decoding: data[at + 4..<at + 8], as: UTF8.self)
            let (header, length) =
                size == 1 && at + 16 <= data.endIndex ? (16, Int(exactly: uInt(data, at + 8, 8)) ?? -1) : (8, size)
            guard length >= header, length <= data.endIndex - at else { break }  // a corrupt size can't overflow
            boxes.append((type, data[at + header..<at + length]))
            at += length
        }
        return boxes
    }

    /// The length in seconds a `sidx` box (whole, with its header) indexes: its references' durations over its
    /// timescale. Nil if it doesn't parse.
    static func indexedLength(sidx box: Data) -> Double? {
        let body = box.dropFirst(8)
        guard let version = body.first else { return nil }
        // Version and flags, reference ID, timescale, then the earliest time and first offset (4 bytes each, 8 in
        // version 1), 2 reserved bytes and the reference count; then 12 bytes per reference, its duration second.
        let timescale = body.count >= 12 ? uInt(body, body.startIndex + 8, 4) : 0
        let countAt = body.startIndex + (version == 1 ? 30 : 22)
        guard timescale > 0, countAt + 2 <= body.endIndex else { return nil }
        let count = Int(uInt(body, countAt, 2))
        let references = countAt + 2
        guard references + count * 12 <= body.endIndex else { return nil }
        let duration = (0..<count).reduce(UInt64(0)) { $0 + uInt(body, references + $1 * 12 + 4, 4) }
        return Double(duration) / Double(timescale)
    }

    /// `count` bytes from `at`, big-endian.
    private static func uInt(_ data: Data, _ at: Data.Index, _ count: Int) -> UInt64 {
        data[at..<at + count].reduce(0) { $0 << 8 | UInt64($1) }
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
