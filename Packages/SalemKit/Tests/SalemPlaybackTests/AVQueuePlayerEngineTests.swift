import AVFoundation
import Testing

@testable import SalemPlayback

/// The real engine, muted, on two short generated files: the queue must advance once per track and then end.
@MainActor
struct AVQueuePlayerEngineTests {
    @Test func advancesFromCurrentItemThenEnds() async throws {
        let first = try silence(named: "first")
        let second = try silence(named: "second")
        let engine = AVQueuePlayerEngine()
        engine.player.isMuted = true
        var upcoming: [URL] = [second]
        var events: [PlaybackEvent] = []
        engine.upcoming = { upcoming.isEmpty ? nil : (upcoming.removeFirst(), 1) }
        engine.onEvent = { if [.advanced, .ended].contains($0) { events.append($0) } }

        engine.load(first, volume: 1, at: 0)
        engine.play()
        for _ in 0..<100 where events.count < 2 {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(events == [.advanced, .ended])
    }

    /// Both tracks are gone before the engine hears of the first change, as when a very short track ends while the
    /// main actor is busy: the advance to the second one still happened, so it's reported before the end.
    @Test func anAdvanceHeardLateIsStillReported() async throws {
        let engine = AVQueuePlayerEngine()
        var upcoming: [URL] = [try silence(named: "second")]
        var events: [PlaybackEvent] = []
        engine.upcoming = { upcoming.isEmpty ? nil : (upcoming.removeFirst(), 1) }
        engine.onEvent = { if [.advanced, .ended].contains($0) { events.append($0) } }

        engine.load(try silence(named: "first"), volume: 1, at: 0)
        engine.player.advanceToNextItem()  // both at once: the KVO callbacks run after this
        engine.player.advanceToNextItem()
        for _ in 0..<100 where events.count < 2 {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(events == [.advanced, .ended])
    }

    /// A file that isn't audio: reported as failed, then skipped as if it had ended.
    @Test func reportsAFileThatCantBePlayedThenMovesOn() async throws {
        let broken = URL.temporaryDirectory.appending(path: "broken-\(UUID().uuidString).m4a")
        try Data("not audio".utf8).write(to: broken)
        let engine = AVQueuePlayerEngine()
        engine.player.isMuted = true
        var upcoming: [URL] = [try silence(named: "after")]
        var events: [PlaybackEvent] = []
        engine.upcoming = { upcoming.isEmpty ? nil : (upcoming.removeFirst(), 1) }
        engine.onEvent = { if [.advanced, .ended, .failed].contains($0) { events.append($0) } }

        engine.load(broken, volume: 1, at: 0)
        engine.play()
        for _ in 0..<100 where events.count < 3 {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(events == [.failed, .advanced, .ended])
    }

    /// The audio mix lowers what's decoded from track 1, where Salem's files keep their audio. Read through an asset
    /// reader, which applies the mix as the player does, on a constant level that ALAC keeps exactly.
    @Test func attenuatesTheAudioTrack() async throws {
        let url = try silence(named: "level", level: 0.5)
        #expect(AVQueuePlayerEngine.item(url, volume: 1).audioMix == nil)
        let mix = try #require(AVQueuePlayerEngine.item(url, volume: 0.5).audioMix)

        let asset = AVURLAsset(url: url)
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(
            audioTracks: try await asset.loadTracks(withMediaType: .audio),
            audioSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
                AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
            ])
        output.audioMix = mix
        reader.add(output)
        reader.startReading()
        var samples: [Float] = []
        while let buffer = output.copyNextSampleBuffer(), let block = CMSampleBufferGetDataBuffer(buffer) {
            var chunk = [Float](repeating: 0, count: CMBlockBufferGetDataLength(block) / 4)
            CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: chunk.count * 4, destination: &chunk)
            samples += chunk
        }
        // A ramp may start the mix: the level is checked past it.
        #expect(samples.count > 4_000)
        #expect(samples.dropFirst(4_000).allSatisfy { abs($0 - 0.25) < 0.001 })
    }

    /// 0.2 s of ALAC at a constant `level` (silence by default) in a temporary .m4a.
    func silence(named name: String, level: Float = 0) throws -> URL {
        let url = URL.temporaryDirectory.appending(path: "\(name)-\(UUID().uuidString).m4a")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatAppleLossless, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1,
            AVEncoderBitDepthHintKey: 16,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_820))
        buffer.frameLength = 8_820
        if let samples = buffer.floatChannelData?[0] { samples.update(repeating: level, count: 8_820) }
        try file.write(from: buffer)
        return url
    }
}
