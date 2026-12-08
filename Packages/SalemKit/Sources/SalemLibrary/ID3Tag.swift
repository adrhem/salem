import Foundation

/// An ID3v2 tag, v2.3 or v2.4, as MP3, WAV and AIFF files carry it (plan D26): its frames under Vorbis comment names,
/// as the iTunes atoms are, `TXXX` frames under their description uppercased (ReplayGain), and its front cover.
///
/// Lenient, as the tags come from any tool: a frame that doesn't fit ends the tag, keeping the frames before it;
/// compressed or encrypted frames are skipped.
struct ID3Tag: Equatable {
    var tags: [String: [String]] = [:]
    /// The front cover, else the first picture.
    var cover: Data?

    /// The whole tag's length from its first 10 bytes (the header, the frames and a v2.4 footer); nil if they aren't a
    /// v2.2, v2.3 or v2.4 header. A v2.2 tag, whose frames aren't read, is still skipped to reach the audio after it.
    static func length(header: some Collection<UInt8>) -> Int? {
        let bytes = Array(header.prefix(10))
        guard bytes.count == 10, bytes[0..<3].elementsEqual("ID3".utf8), (2...4).contains(bytes[3]),
            bytes[6..<10].allSatisfy({ $0 < 0x80 })
        else { return nil }
        return 10 + synchsafe(bytes[6..<10]) + (bytes[3] == 4 && bytes[5] & 0x10 != 0 ? 10 : 0)
    }

    /// From the bytes of a tag, header first. Nil if they don't start with a v2.3 or v2.4 header (v2.2 is from before
    /// 1999: ponytail, no tags).
    init?(_ data: Data) {
        let bytes = Array(data)
        guard let length = Self.length(header: bytes), bytes[3] >= 3 else { return nil }
        let (version, flags) = (bytes[3], bytes[5])
        var body = Array(bytes[10..<min(bytes.count, length)])
        // v2.3 unsynchronizes the whole tag; v2.4 each frame, flagged in the frame.
        if version == 3, flags & 0x80 != 0 { body = Self.resynchronized(body) }
        var at = 0
        if flags & 0x40 != 0, body.count >= 4 {  // an extended header, skipped: v2.4 counts its own size, v2.3 doesn't
            at = version == 4 ? Self.synchsafe(body[0..<4]) : 4 + Self.bigEndian(body[0..<4])
        }
        var pictures: [(type: UInt8, data: Data)] = []
        while at + 10 <= body.count, body[at] != 0 {  // zeros: the padding after the last frame
            let id = String(decoding: body[at..<at + 4], as: UTF8.self)
            let size = version == 4 ? Self.synchsafe(body[at + 4..<at + 8]) : Self.bigEndian(body[at + 4..<at + 8])
            let format = body[at + 9]
            at += 10
            guard size <= body.count - at else { break }
            var frame = Array(body[at..<at + size])
            at += size
            if version == 4 {
                guard format & 0x0C == 0 else { continue }  // compressed or encrypted
                if format & 0x40 != 0 { frame.removeFirst(min(1, frame.count)) }  // a group's ID
                if format & 0x01 != 0 { frame.removeFirst(min(4, frame.count)) }  // the data's length
                if format & 0x02 != 0 || flags & 0x80 != 0 { frame = Self.resynchronized(frame) }
            } else {
                guard format & 0xC0 == 0 else { continue }  // compressed or encrypted
                if format & 0x20 != 0 { frame.removeFirst(min(1, frame.count)) }  // a group's ID
            }
            guard let encoding = frame.first else { continue }
            let rest = frame.dropFirst()
            switch id {
            case "TXXX":
                let (description, value) = Self.firstString(rest, encoding)
                let values = Self.strings(value, encoding)
                if !description.isEmpty, !values.isEmpty { tags[description.uppercased(), default: []] += values }
            case "COMM", "USLT":  // a language, then a description and the text
                let (description, text) = Self.firstString(rest.dropFirst(3), encoding)
                let value = Self.decoded(text, encoding).trimmingCharacters(in: ["\0"])
                // Comments with a description are other tools' data (iTunNORM...).
                if !value.isEmpty, id == "USLT" || description.isEmpty {
                    tags[id == "USLT" ? "LYRICS" : "COMMENT", default: []].append(value)
                }
            case "APIC":  // a MIME type in Latin-1, the picture's type, a description, then the image
                guard let end = rest.firstIndex(of: 0), end + 1 < rest.endIndex else { continue }
                let type = rest[end + 1]
                let (_, image) = Self.firstString(rest[(end + 2)...], encoding)
                if !image.isEmpty { pictures.append((type, Data(image))) }
            case "TRCK", "TPOS":  // "4/10"
                guard let value = Self.strings(rest, encoding).first else { continue }
                let parts = value.split(separator: "/", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                let (number, total) = id == "TRCK" ? ("TRACKNUMBER", "TRACKTOTAL") : ("DISCNUMBER", "DISCTOTAL")
                if let first = parts.first, !first.isEmpty { tags[number, default: []].append(first) }
                if parts.count == 2, !parts[1].isEmpty { tags[total, default: []].append(parts[1]) }
            default:
                // ponytail: a v2.3 genre given as an ID3v1 number ("(17)") stays as it is; a table of the 192 names
                // would turn it into "Rock".
                if let name = Self.vorbisNames[id] {
                    let values = Self.strings(rest, encoding)
                    if !values.isEmpty { tags[name, default: []] += values }
                }
            }
        }
        cover = (pictures.first { $0.type == 3 } ?? pictures.first)?.data
    }

    /// Text frames and their usual Vorbis comment names; v2.3's year and v2.4's recording time are both the date.
    private static let vorbisNames = [
        "TIT2": "TITLE", "TPE1": "ARTIST", "TPE2": "ALBUMARTIST", "TALB": "ALBUM", "TDRC": "DATE", "TYER": "DATE",
        "TCON": "GENRE", "TCOM": "COMPOSER", "TIT1": "GROUPING", "TCOP": "COPYRIGHT", "TSRC": "ISRC",
    ]

    /// The strings in `bytes`, split at their terminators; empty ones are dropped. v2.4 separates multiple values with
    /// a terminator; v2.3 has one value, terminated or not.
    static func strings(_ bytes: ArraySlice<UInt8>, _ encoding: UInt8) -> [String] {
        var strings: [String] = []
        var rest = bytes
        while !rest.isEmpty {
            let (string, after) = firstString(rest, encoding)
            if !string.isEmpty { strings.append(string) }
            rest = after
        }
        return strings
    }

    /// The first string in `bytes`, up to its terminator (a zero byte, two at an even offset in UTF-16), and the bytes
    /// after it.
    static func firstString(
        _ bytes: ArraySlice<UInt8>, _ encoding: UInt8
    ) -> (string: String, rest: ArraySlice<UInt8>) {
        let width = encoding == 1 || encoding == 2 ? 2 : 1
        var end = bytes.startIndex
        while end + width <= bytes.endIndex, !bytes[end..<end + width].allSatisfy({ $0 == 0 }) { end += width }
        let terminated = end + width <= bytes.endIndex
        return (
            decoded(bytes[bytes.startIndex..<min(end, bytes.endIndex)], encoding),
            terminated ? bytes[(end + width)...] : []
        )
    }

    /// 0: Latin-1; 1: UTF-16 with a byte order mark; 2: UTF-16 big-endian; 3: UTF-8.
    static func decoded(_ bytes: ArraySlice<UInt8>, _ encoding: UInt8) -> String {
        let data = Data(bytes)
        let string: String? =
            switch encoding {
            case 0: String(data: data, encoding: .isoLatin1)
            case 1: String(data: data, encoding: .utf16)
            case 2: String(data: data, encoding: .utf16BigEndian)
            default: String(data: data, encoding: .utf8)
            }
        return string ?? ""
    }

    /// Undoes unsynchronization: the zero byte inserted after every 0xFF is removed.
    static func resynchronized(_ bytes: [UInt8]) -> [UInt8] {
        var result: [UInt8] = []
        result.reserveCapacity(bytes.count)
        for (index, byte) in bytes.enumerated() where !(byte == 0 && index > 0 && bytes[index - 1] == 0xFF) {
            result.append(byte)
        }
        return result
    }

    /// Seven bits per byte, big-endian, so no byte of the size looks like the start of an MPEG frame.
    private static func synchsafe(_ bytes: ArraySlice<UInt8>) -> Int {
        bytes.reduce(0) { $0 << 7 | Int($1 & 0x7F) }
    }

    private static func bigEndian(_ bytes: ArraySlice<UInt8>) -> Int {
        bytes.reduce(0) { $0 << 8 | Int($1) }
    }
}
