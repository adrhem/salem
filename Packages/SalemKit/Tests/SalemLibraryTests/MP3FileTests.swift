import AVFoundation
import Foundation
import Testing

@testable import SalemLibrary

struct MP3FileTests {
    /// Its ID3v2.3 tag, and the length Core Audio plays: the frames the Xing header counts, less the delay and padding
    /// its LAME header states.
    @Test func readsTheTagAndTheLengthCoreAudioPlays() async throws {
        let metadata = try await read("tagged")
        #expect(
            metadata.tags == [
                "TITLE": ["Tíme ✓"], "ARTIST": ["One"], "ALBUM": ["Fixtures"], "TRACKNUMBER": ["4"],
                "TRACKTOTAL": ["10"], "REPLAYGAIN_TRACK_GAIN": ["-7.20 dB"], "LYRICS": ["[00:00.05]Línea ✓"],
            ])
        #expect(metadata.cover?.starts(with: [0x89, 0x50, 0x4E, 0x47]) == true)  // PNG
        #expect(abs(metadata.duration - 0.1) < 0.000_1)
        #expect(abs(metadata.duration - (try await playedLength("tagged"))) < 0.000_1)
        let format = try #require(metadata.format)
        #expect(format.codec == "MP3" && format.sampleRate == 44_100 && format.channels == 2 && format.bitDepth == nil)
        #expect(!format.isLossless && (format.bitrate ?? 0) > 0)
    }

    /// No header: by ranges the length assumes a constant bitrate; stored, its frames are counted (MPEG 2: 576 samples
    /// each).
    @Test func withoutAHeaderTheFramesAreCountedOnceStored() async throws {
        let played = try await playedLength("cbr22")
        let estimated = try await read("cbr22")
        #expect(abs(estimated.duration - played) < 576.0 / 22_050)
        #expect(estimated.tags.isEmpty && estimated.format?.sampleRate == 22_050)
        let store = BlobStore(directory: try temporaryDirectory())
        let (blob, stored) = try await store.store(try fixture("cbr22"), id: "cbr22")
        #expect(blob.fileExtension == "mp3")
        #expect(abs(stored.duration - played) < 0.000_1)
        #expect(try Data(contentsOf: store.url(for: blob)) == Data(contentsOf: fixture("cbr22")))
    }

    /// The tag first (past the 64 bytes first read), then the first frame after it: the same as from the whole file.
    @Test func fromRangesTheSameAsFromTheWholeFile() async throws {
        let file = try Data(contentsOf: fixture("tagged"))
        var reads = 0
        let byRanges = try await TrackMetadata.reading(fileExtension: "mp3", size: Int64(file.count), prefix: 64) {
            reads += 1
            return file.subdata(in: Int($0.lowerBound)..<Int($0.upperBound))
        }
        #expect(try await byRanges == read("tagged") && reads == 3)
    }

    /// A stray sync after the tag isn't audio: the first frame is one followed by another.
    @Test func skipsBytesThatOnlyLookLikeAFrame() throws {
        let file = try Data(contentsOf: fixture("cbr22"))
        let audio = try MP3File.audioStart(of: Data([0xFF, 0xF3, 0x80, 0x64, 0x00]) + file)
        #expect(audio.offset == 5 && audio.frame.sampleRate == 22_050 && audio.frame.version == 2)
        #expect(throws: CocoaError.self) { try MP3File.audioStart(of: Data(repeating: 0xFF, count: 100)) }
    }

    /// An ID3v2.2 tag (iTunes, before 2009), larger than the first window: its frames aren't read, but it's skipped to
    /// find the audio after it.
    @Test func skipsAVersion22Tag() async throws {
        let size = 70_000
        let tag = Data("ID3".utf8) + Data([2, 0, 0]) + Data((0..<4).map { UInt8(size >> (7 * (3 - $0)) & 0x7F) })
        let file = tag + Data(count: size) + (try Data(contentsOf: fixture("cbr22")))
        let metadata = try await TrackMetadata.reading(fileExtension: "mp3", size: Int64(file.count)) {
            file.subdata(in: Int($0.lowerBound)..<Int($0.upperBound))
        }
        #expect(metadata.tags.isEmpty && metadata.format?.sampleRate == 22_050)
        #expect(abs(metadata.duration - (try await read("cbr22")).duration) < 0.000_1)
    }

    func read(_ name: String) async throws -> TrackMetadata {
        let file = try Data(contentsOf: fixture(name))
        return try await TrackMetadata.reading(fileExtension: "mp3", size: Int64(file.count)) {
            file.subdata(in: Int($0.lowerBound)..<Int($0.upperBound))
        }
    }

    /// The length AVFoundation plays, with precise timing as the player opens files.
    func playedLength(_ name: String) async throws -> Double {
        try await AVURLAsset(url: fixture(name), options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
            .load(.duration).seconds
    }

    func fixture(_ name: String) throws -> URL {
        try #require(Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: "mp3"))
    }
}
