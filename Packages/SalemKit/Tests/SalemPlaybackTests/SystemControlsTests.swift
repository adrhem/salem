import MediaPlayer
import SalemLibrary
import Testing

@testable import SalemPlayback

#if canImport(UIKit)
    import UIKit
#endif

/// Now Playing follows the controller. One test, because the info and command centers are shared by the whole process.
@MainActor
struct SystemControlsTests {
    @Test func nowPlayingFollowsPlayPauseSeekShuffleAndRepeat() throws {
        let engine = FakeEngine()
        let controller = PlaybackControllerTests.controller(engine, try .inMemory())
        let controls = SystemControls(
            controller: controller, database: try .inMemory(),
            artwork: ArtworkStore(
                directory: URL.temporaryDirectory))
        let center = MPNowPlayingInfoCenter.default()
        #expect(center.nowPlayingInfo == nil)

        controller.play(["a", "b"], in: .folder(sourceID: 1, path: "Album"))
        #expect(center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double == 1)
        controller.seek(to: 12)
        #expect(center.nowPlayingInfo?[MPNowPlayingInfoPropertyElapsedPlaybackTime] as? Double == 12)
        controller.pause()
        #expect(center.nowPlayingInfo?[MPNowPlayingInfoPropertyPlaybackRate] as? Double == 0)

        // CarPlay draws its shuffle and repeat buttons from these.
        let commands = MPRemoteCommandCenter.shared()
        #expect(commands.changeShuffleModeCommand.currentShuffleType == .off)
        #expect(commands.changeRepeatModeCommand.currentRepeatType == .off)
        controller.setShuffle(true)
        controller.setRepeat(.one)
        #expect(commands.changeShuffleModeCommand.currentShuffleType == .items)
        #expect(commands.changeRepeatModeCommand.currentRepeatType == .one)
        _ = controls
    }

    /// CarPlay's shuffle button asks for items when off and collections when on: collections must turn it off.
    @Test func onlyAShuffleOfTracksTurnsShuffleOn() {
        #expect(MPShuffleType.items.turnsShuffleOn)
        #expect(!MPShuffleType.collections.turnsShuffleOn && !MPShuffleType.off.turnsShuffleOn)
    }

    #if canImport(UIKit)
        /// MediaPlayer asks for the cover on its own queue: the closure must not be isolated to the main actor (it was,
        /// and the app stopped on launch as soon as a restored track had a cover).
        @Test func theCoverCanBeDrawnOffTheMainActor() async throws {
            let image = try #require(UIImage(systemName: "music.note"))
            let artwork = SystemControls.artwork(image)
            let drawn = await Task.detached { artwork.image(at: CGSize(width: 10, height: 10)) != nil }.value
            #expect(drawn)
        }
    #endif
}
