import AVFoundation
import MediaPlayer
import OSLog
import SalemCore
import SalemLibrary

#if canImport(UIKit)
    import UIKit
#endif

/// Connects a `PlaybackController` to the system: the audio session, the Now Playing info on the lock screen and in
/// Control Center, and the remote commands that come from there (and from headphones, CarPlay and AirPods).
@MainActor
public final class SystemControls {
    private let controller: PlaybackController
    private let database: LibraryDatabase
    private let artwork: ArtworkStore
    /// The current track's static info (tags, cover), built once per track.
    private var shown: (track: TrackID, info: [String: Any])?
    #if os(iOS)
        private var observations: [NotificationCenter.ObservationToken] = []
    #endif

    public init(controller: PlaybackController, database: LibraryDatabase, artwork: ArtworkStore) {
        self.controller = controller
        self.database = database
        self.artwork = artwork
        controller.onChange = { [weak self] in self?.update() }
        addCommands()
        #if os(iOS)
            setUpAudioSession()
        #endif
        update()
    }

    private func addCommands() {
        let center = MPRemoteCommandCenter.shared()
        let controller = controller
        Self.on(center.playCommand) { _ in controller.play() }
        Self.on(center.pauseCommand) { _ in controller.pause() }
        Self.on(center.togglePlayPauseCommand) { _ in controller.togglePlayPause() }
        Self.on(center.nextTrackCommand) { _ in controller.next() }
        Self.on(center.previousTrackCommand) { _ in controller.previous() }
        Self.on(center.changePlaybackPositionCommand) { position in
            if let position { controller.seek(to: position) }
        }
    }

    // MediaPlayer calls these closures on its own queues. Formed in a main-actor method they would be isolated to the
    // main actor, and Swift 6 stops the app when they're called elsewhere. So they're formed here, nonisolated, and hop.

    /// Runs `action` on the main actor for each `command`, with the target second of a scrub on the lock screen.
    private nonisolated static func on(
        _ command: MPRemoteCommand, _ action: @escaping @MainActor @Sendable (TimeInterval?) -> Void
    ) {
        command.addTarget { event in
            let position = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime
            Task { @MainActor in action(position) }
            return .success
        }
    }

    #if canImport(UIKit)
        nonisolated static func artwork(_ image: UIImage) -> MPMediaItemArtwork {
            MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }
    #endif

    /// Publishes the current track, its position and whether it plays. The system moves the position on by itself
    /// from the rate, so this runs only on changes (`PlaybackController.onChange`), not on a timer.
    func update() {
        let center = MPNowPlayingInfoCenter.default()
        guard let id = controller.queue?.current else {
            shown = nil
            center.nowPlayingInfo = nil
            return
        }
        if shown?.track != id {
            shown = (id, staticInfo(of: id))
        }
        var info = shown?.info ?? [:]
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = controller.elapsed
        info[MPNowPlayingInfoPropertyPlaybackRate] = controller.isPlaying ? 1.0 : 0.0
        center.nowPlayingInfo = info
    }

    private func staticInfo(of id: TrackID) -> [String: Any] {
        guard let track = try? database.track(id) else { return [:] }
        var info: [String: Any] = [
            MPMediaItemPropertyPlaybackDuration: track.duration,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        info[MPMediaItemPropertyTitle] = track.title
        info[MPMediaItemPropertyArtist] = track.artist
        info[MPMediaItemPropertyAlbumTitle] = track.album
        #if canImport(UIKit)
            if let file = track.artworkFile, let image = UIImage(contentsOfFile: artwork.url(for: file).path) {
                info[MPMediaItemPropertyArtwork] = Self.artwork(image)
            }
        #endif
        return info
    }

    #if os(iOS)
        /// `.playback`: plays with the silent switch on and in the background. Not activated here: AVPlayer activates
        /// it on the first play, so opening the app doesn't stop another app's music.
        private func setUpAudioSession() {
            do {
                try AVAudioSession.sharedInstance().setCategory(.playback)
            } catch {
                Logger(subsystem: Bundle.main.bundleIdentifier ?? "Salem", category: "playback").error(
                    "Audio session: \(error)")
            }
            // AVPlayer pauses itself when the session is interrupted (a call, an alarm); resuming is ours to do.
            // iOS 27's typed messages arrive on the main actor.
            let center = NotificationCenter.default
            let session = AVAudioSession.sharedInstance()
            observations = [
                center.addObserver(of: session, for: .didBecomeInactive) { [weak self] _ in
                    self?.controller.save()
                },
                center.addObserver(of: session, for: .resumptionRecommendation) { [weak self] message in
                    if message.recommendation == .shouldResume { self?.controller.play() }
                },
            ]
        }
    #endif
}
