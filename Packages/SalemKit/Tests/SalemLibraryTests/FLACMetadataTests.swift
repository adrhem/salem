import Foundation
import Testing

@testable import SalemLibrary

/// `tagged.flac` comes from `make fixtures`: the reference encoder plus metaflac, 1,850 bytes.
struct FLACMetadataTests {
    let url = Bundle.module.url(forResource: "Fixtures/tagged", withExtension: "flac")!
    let fixture: Data

    init() throws {
        fixture = try Data(contentsOf: url)
    }

    @Test func readsStreamInfo() throws {
        let info = try FLACMetadata(contentsOf: url).streamInfo
        #expect(info.sampleRate == 44_100)
        #expect(info.channels == 1)
        #expect(info.bitsPerSample == 16)
        #expect(info.totalSamples == 4_410)
        #expect(info.duration == 0.1)
        #expect(info.minBlockSize == 4_096 && info.maxBlockSize == 4_096)
        #expect(info.md5.map { String(format: "%02x", $0) }.joined() == "b359e7ed31245b8a7ce55873dd452203")
    }

    @Test func readsEveryTag() throws {
        let tags = try FLACMetadata(contentsOf: url).tags
        #expect(tags["TITLE"] == ["Tíme ✓"])
        #expect(tags["ARTIST"] == ["One", "Two"])
        #expect(tags["TRACKNUMBER"] == ["4"])
        #expect(tags["REPLAYGAIN_TRACK_GAIN"] == ["-7.20 dB"])
        // Written lowercase; keys are case-insensitive, so they're normalized.
        #expect(tags["MUSICBRAINZ_ALBUMID"] == ["f5093c06-23e3-404f-aeaa-40f72885ee3a"])
        #expect(tags.count == 7)
    }

    @Test func readsThePicture() throws {
        let pictures = try FLACMetadata(contentsOf: url).pictures
        #expect(pictures.count == 1)
        let cover = try #require(pictures.first)
        #expect(cover.type == 3 && cover.mimeType == "image/png" && cover.description == "Front")
        #expect(cover.width == 2 && cover.height == 2)
        #expect(cover.data.count == 94)
        #expect(cover.data.starts(with: [0x89, 0x50, 0x4E, 0x47]))
    }

    @Test func audioOffsetPointsAtTheFirstFrame() throws {
        let offset = try FLACMetadata(fixture).audioOffset
        // Frame sync code: 14 bits set, then a reserved 0 and 0 for fixed-size blocks.
        #expect(fixture[offset] == 0xFF && fixture[offset + 1] == 0xF8)
    }

    @Test func skipsAnID3v2TagBeforeTheMarker() throws {
        // A 10-byte ID3v2.4 header declaring 5 bytes of body (syncsafe), then the body.
        let id3 = Data("ID3".utf8) + [4, 0, 0, 0, 0, 0, 5] + Data(count: 5)
        let plain = try FLACMetadata(fixture)
        let tagged = try FLACMetadata(id3 + fixture)
        #expect(tagged.tags == plain.tags && tagged.streamInfo == plain.streamInfo)
        #expect(tagged.audioOffset == plain.audioOffset + 15)
    }

    @Test func worksOnASliceOfLargerData() throws {
        // Slices keep their parent's indices; the reader must not assume they start at 0.
        let padded = Data(count: 7) + fixture
        #expect(try FLACMetadata(padded[7...]) == FLACMetadata(fixture))
    }

    @Test(arguments: [Data(), Data("ftypM4A ".utf8), Data("fLa".utf8)])
    func rejectsWhatIsNotFLAC(data: Data) {
        #expect(throws: FLACError.notFLAC) { try FLACMetadata(data) }
    }

    @Test func rejectsATruncatedFile() {
        #expect(throws: FLACError.truncated) { try FLACMetadata(fixture.prefix(300)) }
    }

    @Test func requiresStreamInfo() {
        #expect(throws: FLACError.invalidStreamInfo) { try FLACMetadata(flac([(type: 1, body: Data(count: 8))])) }
    }

    /// STREAMINFO is always 34 bytes. A file declaring 334 (300 junk bytes after the real ones) used to pass the parser
    /// and then stop the app in the muxer, on every scan.
    @Test(arguments: [33, 35, 334])
    func rejectsAStreamInfoOfAnyOtherSize(size: Int) throws {
        var file = fixture
        let length = [UInt8(size >> 16), UInt8(size >> 8 & 0xFF), UInt8(size & 0xFF)]
        file.replaceSubrange(5..<8, with: length)  // the block header after "fLaC": type, then 3 length bytes
        if size > 34 { file.insert(contentsOf: Data(count: size - 34), at: 42) }
        if size < 34 { file.remove(at: 41) }
        #expect(throws: FLACError.invalidStreamInfo) { try FLACMetadata(file) }
        let source = try temporaryDirectory().appending(path: "bad.flac")
        try file.write(to: source)
        #expect(throws: FLACError.invalidStreamInfo) {
            try FLACRemuxer.remux(source, to: source.deletingLastPathComponent().appending(path: "bad.m4a"))
        }
    }

    @Test func skipsAMalformedCommentBlock() throws {
        // A vendor length of 1,000 bytes in a 4-byte block.
        let metadata = try FLACMetadata(flac([(0, streamInfoBody), (4, Data([0xE8, 0x03, 0, 0]))]))
        #expect(metadata.tags.isEmpty)
        #expect(metadata.streamInfo.sampleRate == 44_100)
    }

    /// The fixture's STREAMINFO block body: right after `fLaC` and the 4-byte block header.
    var streamInfoBody: Data { fixture[8..<42] }

    /// A FLAC file made of `blocks`, the last one flagged as last.
    func flac(_ blocks: [(type: UInt8, body: Data)]) -> Data {
        var data = Data("fLaC".utf8)
        for (i, block) in blocks.enumerated() {
            let last: UInt8 = i == blocks.count - 1 ? 0x80 : 0
            let length = block.body.count
            data += [block.type | last, UInt8(length >> 16), UInt8(length >> 8 & 0xFF), UInt8(length & 0xFF)]
            data += block.body
        }
        return data
    }
}
