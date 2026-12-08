import Foundation

// ponytail: WAV and AIFF are stored as they are, about twice FLAC's size; encoding them to ALAC at sync is the upgrade
// when space bites (plan D26). A float WAV couldn't go to ALAC anyway.

/// WAV: PCM or float samples, stored as it is. Tags from its `id3 ` chunk (as most taggers write), else its RIFF
/// `INFO` list.
enum WAVFile: AudioFileFormat {
    static let extensions: Set<String> = ["wav"]
    static let storedExtension = "wav"

    static func store(_ original: URL, at destination: URL) async throws -> TrackMetadata {
        try await storeAsIs(original, at: destination)
    }

    static func metadata(
        size: Int64, prefix: Int64, read: (Range<Int64>) async throws -> Data
    ) async throws -> TrackMetadata {
        let file = try await Chunks(
            size: size, prefix: prefix, littleEndian: true, read: read, reading: ["fmt ", "id3 ", "ID3 ", "LIST"])
        guard file.magic == "RIFF", file.form == "WAVE", let fmt = file.body("fmt "), fmt.count >= 16,
            let audio = file.lengths["data"]
        else { throw CocoaError(.fileReadCorruptFile) }
        let bytes = Array(fmt)
        func uInt(_ at: Int, _ count: Int) -> Int { bytes[at..<at + count].reversed().reduce(0) { $0 << 8 | Int($1) } }
        let (channels, sampleRate, byteRate) = (uInt(2, 2), uInt(4, 4), uInt(8, 4))
        var (encoding, bits) = (uInt(0, 2), uInt(14, 2))
        if encoding == 0xFFFE, bytes.count >= 26 {  // WAVE_FORMAT_EXTENSIBLE: the valid bits, and the encoding's GUID
            if uInt(18, 2) > 0 { bits = uInt(18, 2) }
            encoding = uInt(24, 2)
        }
        // 1: integer PCM; 3: floating point. Anything else (ADPCM, MP3 in a WAV) isn't a WAV anyone keeps music in.
        guard encoding == 1 || encoding == 3, byteRate > 0, sampleRate > 0 else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        let id3 = (file.body("id3 ") ?? file.body("ID3 ")).flatMap(ID3Tag.init)
        return TrackMetadata(
            duration: Double(audio) / Double(byteRate), tags: id3?.tags ?? Self.info(file.bodies), cover: id3?.cover,
            format: AudioFormat(
                codec: "WAV", sampleRate: sampleRate, bitDepth: bits, channels: channels, bitrate: byteRate * 8))
    }

    /// The tags in the first `LIST` chunk of type `INFO`: chunks inside it, each a four-letter ID, a size and a
    /// zero-terminated string (UTF-8, or Latin-1 from older tools).
    static func info(_ bodies: [(id: String, body: Data)]) -> [String: [String]] {
        guard let list = bodies.first(where: { $0.id == "LIST" && $0.body.prefix(4).elementsEqual("INFO".utf8) })
        else { return [:] }
        let bytes = Array(list.body.dropFirst(4))
        var tags: [String: [String]] = [:]
        var at = 0
        while at + 8 <= bytes.count {
            let id = String(decoding: bytes[at..<at + 4], as: UTF8.self)
            let size = bytes[at + 4..<at + 8].reversed().reduce(0) { $0 << 8 | Int($1) }
            guard size <= bytes.count - at - 8 else { break }
            let text = bytes[at + 8..<at + 8 + size].prefix { $0 != 0 }
            let value = (String(bytes: text, encoding: .utf8) ?? String(bytes: text, encoding: .isoLatin1) ?? "")
                .trimmingCharacters(in: .whitespaces)
            if let name = infoNames[id], !value.isEmpty { tags[name, default: []].append(value) }
            at += 8 + size + size % 2
        }
        return tags
    }

    private static let infoNames = [
        "INAM": "TITLE", "IART": "ARTIST", "IPRD": "ALBUM", "ICRD": "DATE", "IGNR": "GENRE", "ICMT": "COMMENT",
        "ICOP": "COPYRIGHT", "ITRK": "TRACKNUMBER", "IPRT": "TRACKNUMBER",
    ]
}

/// AIFF: big-endian PCM, stored as it is; also AIFF-C holding uncompressed or float samples, as Apple's tools write.
/// Tags from its `ID3 ` chunk.
enum AIFFFile: AudioFileFormat {
    static let extensions: Set<String> = ["aif", "aiff"]
    static let storedExtension = "aiff"

    static func store(_ original: URL, at destination: URL) async throws -> TrackMetadata {
        try await storeAsIs(original, at: destination)
    }

    static func metadata(
        size: Int64, prefix: Int64, read: (Range<Int64>) async throws -> Data
    ) async throws -> TrackMetadata {
        let file = try await Chunks(
            size: size, prefix: prefix, littleEndian: false, read: read, reading: ["COMM", "ID3 ", "id3 "])
        guard file.magic == "FORM", file.form == "AIFF" || file.form == "AIFC", let comm = file.body("COMM"),
            comm.count >= 18
        else { throw CocoaError(.fileReadCorruptFile) }
        let bytes = Array(comm)
        func uInt(_ at: Int, _ count: Int) -> Int { bytes[at..<at + count].reduce(0) { $0 << 8 | Int($1) } }
        let (channels, frames, sampleSize) = (uInt(0, 2), uInt(2, 4), uInt(6, 2))
        let sampleRate = Self.extended(bytes[8..<18])
        // AIFF-C names its encoding: none, little-endian (`sowt`) or float samples. Compressed ones (µ-law, IMA)
        // aren't music anyone keeps.
        let compression =
            file.form == "AIFC" && bytes.count >= 22 ? String(decoding: bytes[18..<22], as: UTF8.self) : "NONE"
        guard ["NONE", "sowt", "twos", "fl32", "FL32", "fl64", "FL64"].contains(compression) else {
            throw CocoaError(.fileReadUnsupportedScheme)
        }
        // A forged rate would overflow `Int` below; no audio is sampled at 10 MHz.
        guard sampleRate >= 1, sampleRate < 10_000_000 else { throw CocoaError(.fileReadCorruptFile) }
        let id3 = (file.body("ID3 ") ?? file.body("id3 ")).flatMap(ID3Tag.init)
        return TrackMetadata(
            duration: Double(frames) / sampleRate, tags: id3?.tags ?? [:], cover: id3?.cover,
            format: AudioFormat(
                codec: "AIFF", sampleRate: Int(sampleRate), bitDepth: sampleSize, channels: channels,
                bitrate: Int(sampleRate) * channels * sampleSize))
    }

    /// An 80-bit IEEE 754 extended-precision number, as AIFF gives its sample rate: a sign and a 15-bit exponent, then
    /// a 64-bit mantissa with an explicit integer bit.
    static func extended(_ bytes: ArraySlice<UInt8>) -> Double {
        let bytes = Array(bytes)
        let exponent = Int(bytes[0] & 0x7F) << 8 | Int(bytes[1])
        let mantissa = bytes[2..<10].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
        let value = Double(mantissa) * pow(2, Double(exponent - 16_383 - 63))
        return bytes[0] & 0x80 != 0 ? -value : value
    }
}

/// A RIFF (WAV) or IFF (AIFF) file read by ranges: a 12-byte header (`RIFF` or `FORM`, the size, the form type), then
/// chunks, each a four-letter ID, a 32-bit size (little-endian in RIFF, big-endian in IFF) and its body, padded to an
/// even length. The chunks are walked by their headers; only the bodies asked for are read, so the audio's is skipped
/// and a tag after it costs one more range.
struct Chunks {
    var magic: String
    var form: String
    /// The chunks asked for, in file order.
    var bodies: [(id: String, body: Data)] = []
    /// Every chunk's body length, the first of each ID.
    var lengths: [String: Int64] = [:]

    /// A body larger than this is skipped, not read: a corrupt size, not a tag.
    static let largestBody: Int64 = 64 << 20

    init(
        size: Int64, prefix: Int64, littleEndian: Bool, read: (Range<Int64>) async throws -> Data,
        reading ids: Set<String>
    ) async throws {
        let start = Data(try await read(0..<min(prefix, size)))
        // The bytes in `range`, from the start when it holds them.
        func bytes(_ range: Range<Int64>) async throws -> Data {
            range.upperBound <= start.count
                ? start.subdata(in: Int(range.lowerBound)..<Int(range.upperBound)) : Data(try await read(range))
        }
        func uInt32(_ bytes: ArraySlice<UInt8>) -> Int64 {
            (littleEndian ? Array(bytes.reversed()) : Array(bytes)).reduce(0) { $0 << 8 | Int64($1) }
        }
        guard size >= 12 else { throw CocoaError(.fileReadCorruptFile) }
        let header = Array(try await bytes(0..<12))
        magic = String(decoding: header[0..<4], as: UTF8.self)
        form = String(decoding: header[8..<12], as: UTF8.self)
        var offset: Int64 = 12
        while offset + 8 <= size {
            let chunk = Array(try await bytes(offset..<offset + 8))
            // Not a chunk ID (four printable ASCII characters): zeros after the last chunk, or audio after a `data`
            // chunk whose size was never written. Walking it would read 8 bytes per request.
            guard chunk[0..<4].allSatisfy({ (0x20...0x7E).contains($0) }) else { break }
            let id = String(decoding: chunk[0..<4], as: UTF8.self)
            // A size past the end (a recorder's placeholder, or a cut file): the chunk runs to the end.
            let length = min(uInt32(chunk[4..<8]), size - offset - 8)
            if lengths[id] == nil { lengths[id] = length }
            if ids.contains(id), length <= Self.largestBody {
                bodies.append((id, try await bytes(offset + 8..<offset + 8 + length)))
            }
            offset += 8 + length + length % 2
        }
    }

    /// The first body of the chunk `id`.
    func body(_ id: String) -> Data? {
        bodies.first { $0.id == id }?.body
    }
}
