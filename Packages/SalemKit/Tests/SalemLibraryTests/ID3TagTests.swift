import Foundation
import Testing

@testable import SalemLibrary

struct ID3TagTests {
    @Test func readsEveryTextEncodingAndNumberTotal() throws {
        let tag = try #require(
            ID3Tag(
                Self.tag(
                    version: 3,
                    Self.frame("TIT2", [1] + Self.utf16("Tíme ✓", bom: true)),  // UTF-16 with BOM
                    // Latin-1, terminated
                    Self.frame("TPE1", [0] + Array("Bj\u{F6}rk".unicodeScalars.map { UInt8($0.value) }) + [0]),
                    Self.frame("TALB", [2] + Self.utf16("Fixtures", bom: false)),  // UTF-16 big-endian
                    Self.frame("TRCK", [3] + Array("4/10".utf8)),
                    Self.frame("TPOS", [3] + Array("1".utf8)),
                    Self.frame("TYER", [3] + Array("1973".utf8)),
                    Self.frame("WOAR", Array("https://example.com".utf8)))))  // a URL frame: not a tag
        #expect(
            tag.tags == [
                "TITLE": ["Tíme ✓"], "ARTIST": ["Björk"], "ALBUM": ["Fixtures"], "TRACKNUMBER": ["4"],
                "TRACKTOTAL": ["10"], "DISCNUMBER": ["1"], "DATE": ["1973"],
            ])
    }

    /// v2.4 separates multiple values with a terminator; ReplayGain comes in `TXXX` frames, lyrics in `USLT`.
    @Test func readsMultipleValuesUserFramesAndLyrics() throws {
        let tag = try #require(
            ID3Tag(
                Self.tag(
                    version: 4,
                    Self.frame("TPE1", [3] + Array("One\0Two\0".utf8)),
                    Self.frame("TXXX", [3] + Array("replaygain_track_gain\0-7.20 dB".utf8)),
                    Self.frame(
                        "TXXX",
                        [1] + Self.utf16("MusicBrainz Album Id", bom: true) + [0, 0]
                            + Self.utf16("f5093c06", bom: true)),
                    Self.frame("COMM", [3] + Array("engiTunNORM\0 000002".utf8)),  // another tool's data
                    Self.frame("COMM", [3] + Array("eng\0Nice".utf8)),
                    Self.frame("USLT", [3] + Array("eng\0[00:01.00]First\n[00:02.00]Second".utf8)))))
        #expect(
            tag.tags == [
                "ARTIST": ["One", "Two"], "REPLAYGAIN_TRACK_GAIN": ["-7.20 dB"], "MUSICBRAINZ ALBUM ID": ["f5093c06"],
                "COMMENT": ["Nice"], "LYRICS": ["[00:01.00]First\n[00:02.00]Second"],
            ])
    }

    @Test func theFrontCoverWinsElseTheFirstPicture() throws {
        func picture(_ type: UInt8, _ bytes: [UInt8]) -> [UInt8] {
            Self.frame("APIC", [3] + Array("image/png\0".utf8) + [type] + Array("desc\0".utf8) + bytes)
        }
        let front = try #require(ID3Tag(Self.tag(version: 4, picture(4, [1, 2]), picture(3, [0, 3, 4]))))
        #expect(front.cover == Data([0, 3, 4]))  // the image's own zero bytes are kept
        #expect(try #require(ID3Tag(Self.tag(version: 3, picture(4, [1, 2])))).cover == Data([1, 2]))
    }

    /// An inserted zero after each 0xFF: over the whole tag in v2.3, per frame (or flagged in the header) in v2.4.
    @Test func undoesUnsynchronization() throws {
        let title: [UInt8] = [0, 0x41, 0xFF, 0xE0]  // Latin-1 "Aÿà": the builder inserts the zero after 0xFF
        let v3 = try #require(ID3Tag(Self.tag(version: 3, flags: 0x80, Self.frame("TPE1", title))))
        let v4 = try #require(ID3Tag(Self.tag(version: 4, Self.frame("TPE1", title, format: 0x02))))
        #expect(v3.tags["ARTIST"] == ["Aÿà"] && v4.tags["ARTIST"] == ["Aÿà"])
        #expect(ID3Tag.resynchronized([0xFF, 0x00, 0x00, 0xFF, 0xFF, 0x00]) == [0xFF, 0x00, 0xFF, 0xFF])
    }

    @Test func skipsCompressedFramesAndTheExtendedHeader() throws {
        let tag = try #require(
            ID3Tag(
                Self.tag(
                    version: 4, flags: 0x40,
                    [0, 0, 0, 6, 1, 0],  // an extended header of 6 bytes, its size synchsafe and counting itself
                    Self.frame("TIT2", [3] + Array("zipped".utf8), format: 0x08),
                    Self.frame("TPE1", [0xAB] + [3] + Array("One".utf8), format: 0x40),  // a group's ID first
                    // The data's length first
                    Self.frame("TALB", [0, 0, 0, 4] + [3] + Array("Fix".utf8), format: 0x01))))
        #expect(tag.tags == ["ARTIST": ["One"], "ALBUM": ["Fix"]])
    }

    /// A frame past the tag's end keeps the frames before it; a v2.2 tag or none at all gives nil.
    @Test func aBrokenTagKeepsWhatItCan() throws {
        var bytes = Self.tag(version: 4, Self.frame("TIT2", [3] + Array("Title".utf8)), Self.frame("TPE1", [3, 65]))
        bytes.removeLast()
        #expect(try #require(ID3Tag(Data(bytes))).tags == ["TITLE": ["Title"]])
        #expect(ID3Tag(Data([0x49, 0x44, 0x33, 2, 0, 0, 0, 0, 0, 0])) == nil)
        #expect(ID3Tag(Data("not a tag at all".utf8)) == nil)
        #expect(ID3Tag.length(header: Self.tag(version: 4, flags: 0x10)) == 20)  // a v2.4 footer counts
    }

    // A tag: header, then frames (and an extended header, given first), the size synchsafe.
    static func tag(version: UInt8, flags: UInt8 = 0, _ frames: [UInt8]...) -> Data {
        var body = frames.flatMap { $0 }
        if version == 3, flags & 0x80 != 0 {  // unsynchronize: a zero after each 0xFF
            body = body.flatMap { $0 == 0xFF ? [0xFF, 0] : [$0] }
        }
        return Data(Array("ID3".utf8) + [version, 0, flags] + synchsafe(body.count) + body)
    }

    static func frame(_ id: String, _ body: [UInt8], format: UInt8 = 0) -> [UInt8] {
        var body = body
        if format & 0x02 != 0 { body = body.flatMap { $0 == 0xFF ? [0xFF, 0] : [$0] } }
        // v2.3 sizes are plain big-endian; under 128 bytes they're the same as synchsafe ones.
        return Array(id.utf8) + synchsafe(body.count) + [0, format] + body
    }

    static func synchsafe(_ value: Int) -> [UInt8] {
        [21, 14, 7, 0].map { UInt8(value >> $0 & 0x7F) }
    }

    static func utf16(_ string: String, bom: Bool) -> [UInt8] {
        (bom ? [0xFE, 0xFF] : []) + string.utf16.flatMap { [UInt8($0 >> 8), UInt8($0 & 0xFF)] }
    }
}
