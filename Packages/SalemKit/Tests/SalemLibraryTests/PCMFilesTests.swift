import Foundation
import Testing

@testable import SalemLibrary

struct PCMFilesTests {
    @Test func anAIFFReadsItsID3Chunk() async throws {
        let metadata = try await read("tagged", "aiff")
        #expect(
            metadata.tags == [
                "TITLE": ["Tíme ✓"], "ARTIST": ["One"], "ALBUMARTIST": ["Various"], "ALBUM": ["Fixtures"],
                "TRACKNUMBER": ["4"], "TRACKTOTAL": ["10"], "DISCNUMBER": ["1"], "DISCTOTAL": ["2"],
                "DATE": ["1973"], "GENRE": ["Rock"], "REPLAYGAIN_TRACK_GAIN": ["-7.20 dB"],
                "LYRICS": ["[00:00.05]Línea ✓"],
            ])
        #expect(metadata.cover?.starts(with: [0x89, 0x50, 0x4E, 0x47]) == true)  // PNG
        #expect(abs(metadata.duration - 0.1) < 0.000_1)
        #expect(
            metadata.format
                == AudioFormat(codec: "AIFF", sampleRate: 44_100, bitDepth: 16, channels: 1, bitrate: 705_600))
    }

    /// A 24-bit, 96 kHz AIFF (its rate an 80-bit float) with a v2.3 tag; an AIFF-C with little-endian samples.
    @Test func readsAIFFsFormats() async throws {
        let hi = try await read("stereo24", "aiff")
        #expect(hi.tags == ["TITLE": ["Tíme ✓"], "ARTIST": ["One"]])
        #expect(abs(hi.duration - 0.06) < 0.000_1)
        #expect(hi.format?.sampleRate == 96_000 && hi.format?.bitDepth == 24 && hi.format?.channels == 2)
        let sowt = try await read("sowt", "aiff")
        #expect(sowt.tags.isEmpty && abs(sowt.duration - 0.1) < 0.000_1 && sowt.format?.bitDepth == 16)
        #expect(sowt.format?.isLossless == true)
    }

    @Test func aWAVReadsItsInfoList() async throws {
        let metadata = try await read("tagged", "wav")
        #expect(
            metadata.tags == [
                "TITLE": ["Tíme ✓"], "ARTIST": ["One"], "ALBUM": ["Fixtures"], "TRACKNUMBER": ["4"], "DATE": ["1973"],
            ])
        #expect(metadata.cover == nil && abs(metadata.duration - 0.1) < 0.000_1)
        #expect(
            metadata.format
                == AudioFormat(codec: "WAV", sampleRate: 44_100, bitDepth: 16, channels: 1, bitrate: 705_600))
    }

    /// As taggers write a WAV's tags (and Salem's test album has them): an `id3 ` chunk after the audio, over the INFO
    /// list. Read by ranges, the audio is skipped: after the start, only the chunk's header and body are read.
    @Test func aWAVsID3ChunkWinsAndIsReadPastTheAudio() async throws {
        let wav = try withID3Chunk(Data(contentsOf: fixture("tagged", "wav")))
        var reads: [Range<Int64>] = []
        let metadata = try await TrackMetadata.reading(fileExtension: "wav", size: Int64(wav.count), prefix: 200) {
            reads.append($0)
            return wav.subdata(in: Int($0.lowerBound)..<Int($0.upperBound))
        }
        #expect(metadata.tags["ALBUMARTIST"] == ["Various"] && metadata.tags["REPLAYGAIN_TRACK_GAIN"] == ["-7.20 dB"])
        #expect(metadata.cover != nil)
        let audioEnd: Int64 = 128 + 8_820  // the data chunk's header at 120, its body after
        #expect(reads.count == 3 && reads.dropFirst().allSatisfy { $0.lowerBound >= audioEnd })
    }

    @Test func fromRangesTheSameAsFromTheWholeFile() async throws {
        for (name, fileExtension) in [("tagged", "aiff"), ("stereo24", "aiff"), ("sowt", "aiff"), ("tagged", "wav")] {
            let file = try Data(contentsOf: fixture(name, fileExtension))
            let byRanges = try await TrackMetadata.reading(
                fileExtension: fileExtension, size: Int64(file.count), prefix: 64
            ) { file.subdata(in: Int($0.lowerBound)..<Int($0.upperBound)) }
            #expect(try await byRanges == read(name, fileExtension), "\(name).\(fileExtension)")
        }
    }

    /// Stored as they are, under their own extension, and AVFoundation finds their audio.
    @Test func storedAsTheyAre() async throws {
        let store = BlobStore(directory: try temporaryDirectory())
        for (name, fileExtension) in [("tagged", "wav"), ("tagged", "aiff"), ("sowt", "aiff")] {
            let url = try fixture(name, fileExtension)
            let (blob, metadata) = try await store.store(url, id: "\(name)-\(fileExtension)")
            #expect(blob.fileExtension == fileExtension)
            #expect(try Data(contentsOf: store.url(for: blob)) == Data(contentsOf: url))
            #expect(try await metadata == read(name, fileExtension))
        }
    }

    /// The server's files are anyone's: a chunk size past the end, or no format chunk, is an error, never a crash.
    @Test func aCorruptFileThrows() async throws {
        let wav = try Data(contentsOf: fixture("tagged", "wav"))
        var huge = wav
        huge.replaceSubrange(124..<128, with: [0xFF, 0xFF, 0xFF, 0xFF])  // the data chunk's size
        let cut = try await read(huge, "wav")  // runs to the end of the file
        #expect(abs(cut.duration - 0.1) < 0.000_1)
        var noFormat = wav
        noFormat.replaceSubrange(12..<16, with: Array("junk".utf8))
        await #expect(throws: CocoaError.self) { try await read(noFormat, "wav") }
        await #expect(throws: CocoaError.self) { try await read(Data("RIFF".utf8), "wav") }
        await #expect(throws: CocoaError.self) { try await read(Data(), "wav") }  // a server's listing said 0 bytes

        // A forged sample rate, about 2^70 Hz: thrown, not an `Int` overflow.
        var aiff = try Data(contentsOf: fixture("sowt", "aiff"))
        let rate = try #require(aiff.firstRange(of: Data("COMM".utf8))).lowerBound + 16
        aiff.replaceSubrange(rate..<rate + 2, with: [0x40, 0x45])
        await #expect(throws: CocoaError.self) { try await read(aiff, "aiff") }
    }

    /// Zeros after the last chunk (or audio past a `data` chunk whose size was never written) end the walk: read by
    /// ranges, each would cost a request per 8 bytes.
    @Test func theWalkStopsAtWhatIsntAChunk() async throws {
        let wav = try Data(contentsOf: fixture("tagged", "wav")) + Data(count: 100_000)
        var reads = 0
        let metadata = try await TrackMetadata.reading(fileExtension: "wav", size: Int64(wav.count), prefix: 64) {
            reads += 1
            return wav.subdata(in: Int($0.lowerBound)..<Int($0.upperBound))
        }
        #expect(reads < 10 && abs(metadata.duration - 0.1) < 0.000_1)
    }

    func read(_ name: String, _ fileExtension: String) async throws -> TrackMetadata {
        try await read(Data(contentsOf: fixture(name, fileExtension)), fileExtension)
    }

    func read(_ file: Data, _ fileExtension: String) async throws -> TrackMetadata {
        try await TrackMetadata.reading(
            fileExtension: fileExtension, size: Int64(file.count), prefix: Int64(file.count)
        ) {
            file.subdata(in: Int($0.lowerBound)..<Int($0.upperBound))
        }
    }

    func fixture(_ name: String, _ fileExtension: String) throws -> URL {
        try #require(Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: fileExtension))
    }

    /// `wav` with tagged.aiff's ID3 chunk appended as an `id3 ` chunk, the RIFF size grown to match.
    func withID3Chunk(_ wav: Data) throws -> Data {
        let aiff = try Data(contentsOf: fixture("tagged", "aiff"))
        let id3 = aiff[try #require(aiff.firstRange(of: Data("ID3 ".utf8))).lowerBound...]  // the chunk, last
        let length = Int(id3.dropFirst(4).prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) })
        let body = id3.dropFirst(8).prefix(length)
        var chunk = Data("id3 ".utf8) + withUnsafeBytes(of: UInt32(length).littleEndian) { Data($0) } + body
        if length % 2 == 1 { chunk.append(0) }
        var result = wav + chunk
        let riffSize = UInt32(result.count - 8).littleEndian
        result.replaceSubrange(4..<8, with: withUnsafeBytes(of: riffSize) { Data($0) })
        return result
    }
}
