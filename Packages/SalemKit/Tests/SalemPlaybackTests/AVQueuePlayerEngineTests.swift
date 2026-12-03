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
        engine.upcoming = { upcoming.isEmpty ? nil : upcoming.removeFirst() }
        engine.onEvent = { if [.advanced, .ended].contains($0) { events.append($0) } }

        engine.load(first, at: 0)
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
        engine.upcoming = { upcoming.isEmpty ? nil : upcoming.removeFirst() }
        engine.onEvent = { if [.advanced, .ended].contains($0) { events.append($0) } }

        engine.load(try silence(named: "first"), at: 0)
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
        engine.upcoming = { upcoming.isEmpty ? nil : upcoming.removeFirst() }
        engine.onEvent = { if [.advanced, .ended, .failed].contains($0) { events.append($0) } }

        engine.load(broken, at: 0)
        engine.play()
        for _ in 0..<100 where events.count < 3 {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(events == [.failed, .advanced, .ended])
    }

    /// 0.2 s of ALAC silence in a temporary .m4a.
    func silence(named name: String) throws -> URL {
        let url = URL.temporaryDirectory.appending(path: "\(name)-\(UUID().uuidString).m4a")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1))
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatAppleLossless, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 1,
            AVEncoderBitDepthHintKey: 16,
        ]
        let file = try AVAudioFile(forWriting: url, settings: settings)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_820))
        buffer.frameLength = 8_820
        try file.write(from: buffer)
        return url
    }
}
