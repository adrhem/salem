import Foundation

/// MP3, stored as it is and played with precise timing (plan D26). Core Audio trims the encoder's delay and padding
/// that a LAME header states, so an album with one plays gapless. Tags from the ID3v2 tag at its start.
enum MP3File: AudioFileFormat {
    static let extensions: Set<String> = ["mp3"]
    static let storedExtension = "mp3"

    /// The whole file at hand, one without a Xing or VBRI header gets its length from its frames, counted.
    static func store(_ original: URL, at destination: URL) async throws -> TrackMetadata {
        var metadata = try await storeAsIs(original, at: destination)
        let file = try Data(contentsOf: destination, options: .alwaysMapped)
        let tagLength = ID3Tag.length(header: file.prefix(10)).flatMap { $0 <= file.count ? $0 : nil } ?? 0
        let audio = try audioStart(of: file.subdata(in: tagLength..<min(tagLength + 65_536, file.count)))
        if audio.header.frames == nil, let rate = metadata.format?.sampleRate {
            let offset = tagLength + audio.offset
            metadata.duration = Double(countSamples(file, from: offset)) / Double(rate)
            metadata.format?.bitrate = audioBitrate(bytes: Int64(file.count - offset), metadata.duration)
        }
        return metadata
    }

    /// The tag's size is in its header; the first frame after it says the rest. Its Xing (VBR) or Info (CBR) header,
    /// or a VBRI one, counts the frames; a LAME header there adds the delay and padding that Core Audio trims, so the
    /// length is the one it plays. Without one, the length assumes a constant bitrate (ponytail: a VBR file without
    /// a header shows an approximate length until it's downloaded, when `store` counts its frames).
    static func metadata(
        size: Int64, prefix: Int64, read: (Range<Int64>) async throws -> Data
    ) async throws -> TrackMetadata {
        let start = Data(try await read(0..<min(prefix, size)))
        func bytes(_ range: Range<Int64>) async throws -> Data {
            range.upperBound <= start.count
                ? start.subdata(in: Int(range.lowerBound)..<Int(range.upperBound)) : Data(try await read(range))
        }
        var tag: ID3Tag?
        var tagLength: Int64 = 0
        if let length = ID3Tag.length(header: start.prefix(10)), Int64(length) <= size {
            tagLength = Int64(length)
            tag = ID3Tag(try await bytes(0..<tagLength))
        }
        let window = try await bytes(tagLength..<min(tagLength + 65_536, size))
        let audio = try audioStart(of: window)
        let frame = audio.frame
        let samples =
            audio.header.frames.map { max(0, $0 * frame.samples - audio.header.delay - audio.header.padding) }
        let audioBytes = size - tagLength - Int64(audio.offset)
        let duration =
            samples.map { Double($0) / Double(frame.sampleRate) } ?? Double(audioBytes * 8) / Double(frame.bitrate)
        return TrackMetadata(
            duration: duration, tags: tag?.tags ?? [:], cover: tag?.cover,
            format: AudioFormat(
                codec: "MP3", sampleRate: frame.sampleRate, bitDepth: nil, channels: frame.channels,
                bitrate: audioBitrate(bytes: audioBytes, duration)))
    }

    private static func audioBitrate(bytes: Int64, _ duration: Double) -> Int? {
        duration > 0 ? Int(Double(bytes * 8) / duration) : nil
    }

    /// The first frame in `data` (the bytes after the tag): the first sync whose header reads and is followed by
    /// another (or the end of `data`), so stray bytes after the tag aren't taken for audio. Its offset, and the header
    /// it carries.
    static func audioStart(of data: Data) throws -> (offset: Int, frame: Frame, header: Header) {
        let bytes = Array(data)
        var at = 0
        while at + 4 <= bytes.count {
            if let frame = Frame(bytes[at..<at + 4]) {
                let next = at + frame.length
                if next + 4 > bytes.count
                    || Frame(bytes[next..<next + 4]).map({ $0.sampleRate == frame.sampleRate }) == true
                {
                    return (at, frame, Header(bytes[at..<min(bytes.count, next)], frame))
                }
            }
            at += 1
        }
        throw CocoaError(.fileReadCorruptFile)
    }

    /// The samples in the frames from `offset` on, up to the first that doesn't read (an ID3v1 or APE tag at the end).
    static func countSamples(_ data: Data, from offset: Int) -> Int {
        var (at, samples) = (data.startIndex + offset, 0)
        while at + 4 <= data.endIndex, let frame = Frame(data[at..<at + 4]), at + frame.length <= data.endIndex {
            samples += frame.samples
            at += frame.length
        }
        return samples
    }

    /// An MPEG audio frame header: 11 sync bits, the version, the layer, the bitrate, the sample rate, padding and the
    /// channel mode. Layer III only.
    struct Frame {
        /// 1, 2, or 25 for MPEG 2.5.
        var version: Int
        var bitrate: Int
        var sampleRate: Int
        var channels: Int
        /// In bytes, header included.
        var length: Int
        var samples: Int

        init?(_ header: some Collection<UInt8>) {
            let b = Array(header)
            guard b.count >= 4, b[0] == 0xFF, b[1] & 0xE0 == 0xE0, (b[1] >> 1) & 3 == 1 else { return nil }
            let versions = [25, 0, 2, 1]
            version = versions[Int(b[1] >> 3 & 3)]
            let (bitrateIndex, rateIndex) = (Int(b[2] >> 4), Int(b[2] >> 2 & 3))
            guard version != 0, (1...14).contains(bitrateIndex), rateIndex < 3 else { return nil }
            let kbps =
                version == 1
                ? [0, 32, 40, 48, 56, 64, 80, 96, 112, 128, 160, 192, 224, 256, 320]
                : [0, 8, 16, 24, 32, 40, 48, 56, 64, 80, 96, 112, 128, 144, 160]
            let rates = [1: [44_100, 48_000, 32_000], 2: [22_050, 24_000, 16_000], 25: [11_025, 12_000, 8_000]]
            bitrate = kbps[bitrateIndex] * 1_000
            sampleRate = rates[version]![rateIndex]
            channels = b[3] >> 6 == 3 ? 1 : 2
            samples = version == 1 ? 1_152 : 576
            length = (version == 1 ? 144 : 72) * bitrate / sampleRate + Int(b[2] >> 1 & 1)
        }
    }

    /// The first frame's own header, if it carries one: Xing (VBR) or Info (CBR) after the side information, or VBRI
    /// at 36 bytes; a LAME header after Xing's fields states the encoder's delay and padding.
    struct Header {
        var frames: Int?
        var delay = 0
        var padding = 0

        init(_ frame: ArraySlice<UInt8>, _ info: Frame) {
            let b = Array(frame)
            func uInt(_ at: Int, _ count: Int) -> Int? {
                at + count <= b.count ? b[at..<at + count].reduce(0) { $0 << 8 | Int($1) } : nil
            }
            func tag(_ at: Int) -> String? {
                at + 4 <= b.count ? String(decoding: b[at..<at + 4], as: UTF8.self) : nil
            }
            // The side information's size: 32 or 17 bytes in MPEG 1 (stereo or mono), 17 or 9 in MPEG 2 and 2.5.
            let xing = 4 + (info.version == 1 ? (info.channels == 2 ? 32 : 17) : (info.channels == 2 ? 17 : 9))
            if ["Xing", "Info"].contains(tag(xing)), let flags = uInt(xing + 4, 4) {
                var at = xing + 8
                if flags & 1 != 0 {
                    frames = uInt(at, 4)
                    at += 4
                }
                if flags & 2 != 0 { at += 4 }  // bytes
                if flags & 4 != 0 { at += 100 }  // table of contents
                if flags & 8 != 0 { at += 4 }  // quality
                // The LAME header: a 9-character encoder ("LAME3.100", "Lavc61.19"), 12 bytes, then the delay and
                // padding, 12 bits each. Only whole within the frame: Core Audio ignores a cut one.
                if at + 4 <= b.count, b[at..<at + 4].allSatisfy({ (0x20...0x7E).contains($0) }),
                    let both = uInt(at + 21, 3)
                {
                    (delay, padding) = (both >> 12, both & 0xFFF)
                }
            } else if tag(36) == "VBRI" {
                frames = uInt(36 + 14, 4)
            }
        }
    }
}
