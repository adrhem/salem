import Foundation
import SalemCore
import Testing

@testable import SalemPlayback

/// The controller against a fake engine: `finishTrack()` stands in for the end of the current track.
@MainActor
struct PlaybackControllerTests {
    let engine = FakeEngine()
    let controller: PlaybackController
    let tracks = ["a", "b", "c", "d"]

    init() {
        controller = PlaybackController(
            engine: engine, trackURL: { URL(filePath: "/\($0).m4a") }, rng: SplitMix64(seed: 7))
    }

    @Test func playingFromATrackLoadsItAndQueuesTheNextOne() {
        controller.play(tracks, from: .folder(path: "Album"), startingAt: "b")
        #expect(engine.playing == "b" && engine.queued == "c")
        #expect(controller.isPlaying && controller.queue?.current == "b")
    }

    @Test func eachEndMovesTheQueueToWhatTheEngineQueued() {
        controller.play(tracks, from: .folder(path: "Album"))
        engine.finishTrack()
        #expect(controller.queue?.current == "b" && engine.queued == "c")
    }

    @Test func theEndOfTheQueueWithRepeatOffStopsAtTheTop() {
        controller.play(tracks, from: .folder(path: "Album"), startingAt: "d")
        #expect(engine.queued == nil)
        engine.finishTrack()
        #expect(engine.playing == "a" && !controller.isPlaying && controller.queue?.current == "a")
    }

    /// The invariant behind `upcoming`: with shuffle + repeat all, every cycle end reshuffles, and the engine must still
    /// play exactly what the queue says.
    @Test func withShuffleAndRepeatAllTheEngineAndTheQueueNeverDisagree() {
        controller.setShuffle(true)
        controller.setRepeat(.all)
        controller.play(tracks, from: .folder(path: "Album"))
        var played: [String] = []
        for _ in 0..<(tracks.count * 25) {
            #expect(engine.playing == controller.queue?.current)
            played.append(engine.playing ?? "")
            engine.finishTrack()
        }
        // 25 cycles, each a full permutation.
        for cycle in stride(from: 0, to: played.count, by: tracks.count) {
            #expect(Set(played[cycle..<cycle + tracks.count]) == Set(tracks))
        }
    }

    @Test func repeatOneRepeatsAtTheEndButNotOnASkip() {
        controller.setRepeat(.one)
        controller.play(tracks, from: .folder(path: "Album"))
        #expect(engine.queued == "a")
        engine.finishTrack()
        #expect(engine.playing == "a" && engine.queued == "a")
        controller.next()
        #expect(engine.playing == "b" && engine.queued == "b" && controller.rules.repeatMode == .one)
    }

    @Test func aSkipOnTheLastTrackWithRepeatOffStops() {
        controller.play(tracks, from: .folder(path: "Album"), startingAt: "d")
        controller.next()
        #expect(engine.playing == "a" && !controller.isPlaying)
    }

    @Test func previousRestartsAfterThreeSecondsAndGoesBackBefore() {
        controller.play(tracks, from: .folder(path: "Album"), startingAt: "c")
        engine.elapsed = 10
        controller.previous()
        #expect(engine.playing == "c" && engine.elapsed == 0)
        engine.elapsed = 1
        controller.previous()
        #expect(engine.playing == "b" && engine.queued == "c")
    }

    @Test func turningShuffleOnKeepsTheTrackAndRequeues() {
        controller.play(tracks, from: .folder(path: "Album"))
        engine.elapsed = 42
        controller.setShuffle(true)
        #expect(engine.playing == "a" && engine.elapsed == 42 && engine.loads == 1)
        #expect(engine.queued == controller.queue.map { $0.trackIDs[$0.order[1]] })
    }

    @Test func aPauseFromTheSystemReachesTheController() {
        controller.play(tracks, from: .folder(path: "Album"))
        engine.pause()  // e.g. a phone call
        #expect(!controller.isPlaying)
    }
}

/// Plays nothing: it records what it was told and reports as AVQueuePlayerEngine would.
@MainActor
final class FakeEngine: PlaybackEngine {
    var onEvent: ((PlaybackEvent) -> Void)?
    var upcoming: (() -> URL?)?
    var isPlaying = false
    var elapsed: TimeInterval = 0
    /// Tracks by ID (the URL's file name without extension).
    private(set) var playing: String?
    private(set) var queued: String?
    private(set) var loads = 0

    func load(_ url: URL, at time: TimeInterval) {
        playing = id(url)
        elapsed = time
        loads += 1
        refreshUpcoming()
    }

    func refreshUpcoming() {
        queued = upcoming?().map(id)
    }

    func play() {
        isPlaying = true
        onEvent?(.playingChanged)
    }

    func pause() {
        isPlaying = false
        onEvent?(.playingChanged)
    }

    func seek(to time: TimeInterval) {
        elapsed = time
    }

    func finishTrack() {
        elapsed = 0
        playing = queued
        if queued != nil {
            onEvent?(.advanced)
            refreshUpcoming()
        } else {
            onEvent?(.ended)
        }
    }

    private func id(_ url: URL) -> String {
        url.deletingPathExtension().lastPathComponent
    }
}
