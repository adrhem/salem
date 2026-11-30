import Foundation
import Testing

@testable import SalemLibrary

/// The frame walk and the MP4 structure. Decoding the result with AVFoundation is `RemuxVerifierTests`' job.
struct FLACRemuxerTests {
    let tagged = try! Data(contentsOf: Bundle.module.url(forResource: "Fixtures/tagged", withExtension: "flac")!)
    let stereo24 = try! Data(contentsOf: Bundle.module.url(forResource: "Fixtures/stereo24", withExtension: "flac")!)

    // MARK: Frames

    @Test func findsEveryFrameIncludingTheShorterLastOne() throws {
        let metadata = try FLACMetadata(tagged)
        let frames = try metadata.frames(in: tagged)
        #expect(frames.map(\.samples) == [4_096, 314])
        #expect(frames.first?.offset == metadata.audioOffset)
        #expect(frames[0].offset + frames[0].size == frames[1].offset)
        #expect(frames[1].offset + frames[1].size == tagged.count)
        #expect(try FLACMetadata(stereo24).frames(in: stereo24).map(\.samples) == [2_048, 2_048, 1_664])
    }

    @Test func ignoresATrailingID3v1Tag() throws {
        let withTag = tagged + Data("TAG".utf8) + Data(count: 125)
        #expect(try FLACMetadata(withTag).frames(in: withTag) == FLACMetadata(tagged).frames(in: tagged))
    }

    @Test func rejectsAFrameThatFailsItsCRC() throws {
        var corrupt = tagged
        let offset = try FLACMetadata(tagged).audioOffset
        corrupt[offset + 100] ^= 0x01
        #expect(throws: FLACError.invalidFrame(offset: offset)) { try FLACMetadata(corrupt).frames(in: corrupt) }
    }

    @Test func rejectsALengthThatDisagreesWithStreamInfo() throws {
        var wrong = tagged
        wrong[25] += 1  // last byte of STREAMINFO's total samples (4,410 = 0x113A)
        #expect(throws: FLACError.sampleCountMismatch) { try FLACMetadata(wrong).frames(in: wrong) }
    }

    // MARK: MP4

    @Test func writesTheSampleTableAndCopiesTheFramesUnchanged() throws {
        let (mp4, metadata) = try remux(tagged)
        let boxes = Box.parse(mp4)
        #expect(boxes.map(\.type) == ["ftyp", "moov", "mdat"])
        #expect(boxes[0].body == Data("M4A ".utf8) + [0, 0, 0, 0] + Data("M4A mp42isom".utf8))

        let stbl = try #require(boxes[1]["trak/mdia/minf/stbl"])
        #expect(stbl.children.map(\.type) == ["stsd", "stts", "stsc", "stsz", "stco"])  // no stss
        #expect(stbl["stts"]?.uint32s == [0, 2, 1, 4_096, 1, 314])  // version+flags, count, (count, duration)...
        #expect(stbl["stsc"]?.uint32s == [0, 1, 1, 2, 1])
        #expect(stbl["stsz"]?.uint32s == [0, 0, 2, 1_205, 130])

        let audio = tagged[metadata.audioOffset...]
        let chunkOffset = try #require(stbl["stco"]?.uint32s.last)
        #expect(mp4[chunkOffset...] == audio)
        #expect(boxes[2].body == audio)

        let mdhd = try #require(boxes[1]["trak/mdia/mdhd"]?.uint32s)
        #expect(mdhd[3] == 44_100 && mdhd[4] == 4_410)  // timescale, duration in samples
    }

    @Test func dfLaHoldsStreamInfoOnly() throws {
        let (mp4, _) = try remux(tagged)
        let entry = try #require(Box.parse(mp4)[1]["trak/mdia/minf/stbl/stsd"]?.sampleEntry)
        let dfLa = try #require(entry.entryChildren.first { $0.type == "dfLa" })
        // Version and flags 0, then STREAMINFO flagged as the last block, copied from the source.
        #expect(dfLa.body == Data([0, 0, 0, 0, 0x80, 0, 0, 34]) + tagged[8..<42])
        // Apple's decoder refuses a dfLa box over 256 bytes, so tags and pictures stay out.
        #expect(dfLa.body.count + 8 <= 256)
    }

    @Test func describesTheAudioInTheSampleEntry() throws {
        let entry = try #require(Box.parse(try remux(stereo24).mp4)[1]["trak/mdia/minf/stbl/stsd"]?.sampleEntry)
        #expect(entry.type == "fLaC")
        #expect(entry.uint16(at: 16) == 2 && entry.uint16(at: 18) == 24)  // channels, bits per sample
        #expect(entry.uint16(at: 24) == 48_000)  // 96 kHz doesn't fit the 16-bit field
        let mdhd = try #require(Box.parse(try remux(stereo24).mp4)[1]["trak/mdia/mdhd"]?.uint32s)
        #expect(mdhd[3] == 96_000 && mdhd[4] == 5_760)  // the real rate lives in the media timescale
    }

    @Test(arguments: [
        (44_100, 44_100), (65_535, 65_535), (88_200, 44_100), (96_000, 48_000), (176_400, 44_100),
        (192_000, 48_000), (100_001, 65_535),
    ])
    func sampleRateField(rate: Int, field: Int) {
        #expect(FLACRemuxer.sampleRateField(rate) == field)
    }

    @Test func leavesNoFileWhenAFrameIsBad() throws {
        var corrupt = tagged
        corrupt[try FLACMetadata(tagged).audioOffset + 100] ^= 0x01
        let directory = try temporaryDirectory()
        let source = directory.appending(path: "bad.flac")
        let destination = directory.appending(path: "bad.m4a")
        try corrupt.write(to: source)
        #expect(throws: FLACError.self) { try FLACRemuxer.remux(source, to: destination) }
        #expect(!FileManager.default.fileExists(atPath: destination.path))
    }

    // MARK: Helpers

    func remux(_ flac: Data) throws -> (mp4: Data, metadata: FLACMetadata) {
        let directory = try temporaryDirectory()
        let source = directory.appending(path: "in.flac")
        let destination = directory.appending(path: "out.m4a")
        try flac.write(to: source)
        let metadata = try FLACRemuxer.remux(source, to: destination)
        return (try Data(contentsOf: destination), metadata)
    }
}

/// A new, empty folder for one test's files.
func temporaryDirectory() throws -> URL {
    let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

/// Just enough of an MP4 reader to check the remuxer's output: boxes, their bodies and their children.
struct Box {
    var type: String
    var body: Data

    static let containers: Set = ["moov", "trak", "mdia", "minf", "stbl", "dinf"]

    static func parse(_ data: Data) -> [Box] {
        var boxes: [Box] = []
        var offset = data.startIndex
        while offset + 8 <= data.endIndex {
            let size = Int(data[offset..<offset + 4].reduce(0) { $0 << 8 | UInt32($1) })
            let type = String(decoding: data[offset + 4..<offset + 8], as: UTF8.self)
            boxes.append(Box(type: type, body: data[offset + 8..<offset + size]))
            offset += size
        }
        return boxes
    }

    var children: [Box] { Box.containers.contains(type) ? Box.parse(body) : [] }

    /// The descendant at a "/"-separated path of types.
    subscript(path: String) -> Box? {
        path.split(separator: "/").reduce(self as Box?) { box, type in box?.children.first { $0.type == type } }
    }

    /// The body read as big-endian 32-bit integers.
    var uint32s: [Int] {
        stride(from: body.startIndex, to: body.endIndex - 3, by: 4).map { i in
            body[i..<i + 4].reduce(0) { $0 << 8 | Int($1) }
        }
    }

    func uint16(at offset: Int) -> Int {
        Int(body[body.startIndex + offset]) << 8 | Int(body[body.startIndex + offset + 1])
    }

    /// `stsd`'s single sample entry, after its version, flags and entry count.
    var sampleEntry: Box? { Box.parse(body.dropFirst(8)).first }

    /// An audio sample entry's child boxes (e.g. `dfLa`), after its 28 bytes of fixed fields.
    var entryChildren: [Box] { Box.parse(body.dropFirst(28)) }
}
