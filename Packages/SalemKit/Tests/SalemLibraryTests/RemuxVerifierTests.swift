import AVFoundation
import Foundation
import Testing

@testable import SalemLibrary

/// Decodes remuxed fixtures with AVFoundation, the decoder that plays them (plan D2).
struct RemuxVerifierTests {
    @Test(arguments: ["tagged", "stereo24"])
    func aRemuxedFixtureDecodesToTheOriginalAudio(name: String) async throws {
        let (source, remuxed, metadata) = try remux(fixture(name))
        try await RemuxVerifier.verify(remuxed, original: source, metadata: metadata)
        // The same check, spelled out: the decoded audio hashes to STREAMINFO's MD5.
        #expect(try await RemuxVerifier.decode(remuxed, metadata.streamInfo).md5 == metadata.streamInfo.md5)
    }

    @Test(arguments: [("tagged", 4_410, 44_100), ("stereo24", 5_760, 96_000)])
    func theLastFrameKeepsItsRealLength(name: String, samples: Int64, rate: Int32) async throws {
        let (_, remuxed, _) = try remux(fixture(name))
        // Exact to the sample: what makes back-to-back tracks gapless.
        #expect(try await AVURLAsset(url: remuxed).load(.duration) == CMTime(value: samples, timescale: rate))
    }

    @Test func withoutAnMD5ItComparesAgainstTheOriginal() async throws {
        var flac = try fixture("tagged")
        flac.replaceSubrange(26..<42, with: Data(count: 16))  // STREAMINFO's MD5, left empty by some encoders
        let (source, remuxed, metadata) = try remux(flac)
        try await RemuxVerifier.verify(remuxed, original: source, metadata: metadata)
    }

    /// Some encoders leave the length unset (0): the frames give it, so the track still gets its real duration and
    /// the decode is still held to it.
    @Test func withoutALengthTheFramesGiveIt() async throws {
        var flac = try fixture("tagged")
        flac[21] &= 0xF0  // the low 36 bits of STREAMINFO's packed fields: total samples
        flac.replaceSubrange(22..<26, with: Data(count: 4))
        let (source, remuxed, metadata) = try remux(flac)
        #expect(metadata.streamInfo.totalSamples == 4_410)
        #expect(TrackMetadata(flac: metadata).duration == 0.1)
        try await RemuxVerifier.verify(remuxed, original: source, metadata: metadata)
    }

    /// Without the length and without the MD5 (a streamed encode), the only reference left is decoding the original.
    /// AVFoundation can't open a native FLAC of unknown length (-12780); AudioToolbox can, sample-exact.
    @Test func withoutALengthOrAnMD5ItComparesAgainstAnAudioToolboxDecode() async throws {
        let (source, remuxed, metadata) = try remux(streamed(fixture("tagged")))
        try await RemuxVerifier.verify(remuxed, original: source, metadata: metadata)
        let intact = try FLACMetadata(fixture("tagged")).streamInfo
        let decoded = try RemuxVerifier.decodeWithAudioToolbox(source, metadata.streamInfo)
        #expect(decoded.md5 == intact.md5 && decoded.samples == 4_410)  // no padded last frame

        let (other, _, _) = try remux(streamed(fixture("stereo24")))
        await #expect(throws: FLACError.audioMismatch) {
            try await RemuxVerifier.verify(remuxed, original: other, metadata: metadata)
        }
    }

    /// `flac` as an encoder writing to a pipe leaves it: STREAMINFO without the length or the MD5.
    func streamed(_ flac: Data) -> Data {
        var flac = flac
        flac[21] &= 0xF0
        flac.replaceSubrange(22..<42, with: Data(count: 20))
        return flac
    }

    @Test func aWrongMD5FailsTheCheck() async throws {
        var flac = try fixture("tagged")
        flac[26] ^= 0xFF
        let (source, remuxed, metadata) = try remux(flac)
        await #expect(throws: FLACError.audioMismatch) {
            try await RemuxVerifier.verify(remuxed, original: source, metadata: metadata)
        }
    }

    @Test func anotherFilesAudioFailsTheCheck() async throws {
        let (source, _, metadata) = try remux(fixture("tagged"))
        let (_, other, _) = try remux(fixture("stereo24"))
        await #expect(throws: (any Error).self) {
            try await RemuxVerifier.verify(other, original: source, metadata: metadata)
        }
    }

    func fixture(_ name: String) throws -> Data {
        try Data(contentsOf: try #require(Bundle.module.url(forResource: "Fixtures/\(name)", withExtension: "flac")))
    }

    func remux(_ flac: Data) throws -> (source: URL, remuxed: URL, metadata: FLACMetadata) {
        let directory = try temporaryDirectory()
        let source = directory.appending(path: "in.flac")
        let remuxed = directory.appending(path: "out.m4a")
        try flac.write(to: source)
        return (source, remuxed, try FLACRemuxer.remux(source, to: remuxed))
    }
}
