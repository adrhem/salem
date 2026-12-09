import AVFoundation
import MediaPlayer
import OSLog
import SalemCore
import SalemLibrary

#if canImport(UIKit)
    import UIKit
    typealias ArtworkImage = UIImage
#elseif canImport(AppKit)
    import AppKit
    typealias ArtworkImage = NSImage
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
        private var routeChanges: (any NSObjectProtocol)?
        /// The last route logged (`logRoute`).
        private var loggedRoute: String?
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
        Self.on(center.playCommand, "play") { _ in controller.play() }
        Self.on(center.pauseCommand, "pause") { _ in controller.pause() }
        Self.on(center.togglePlayPauseCommand, "toggle") { _ in controller.togglePlayPause() }
        Self.on(center.nextTrackCommand, "next") { _ in controller.next() }
        Self.on(center.previousTrackCommand, "previous") { _ in controller.previous() }
        Self.on(center.changePlaybackPositionCommand, "position") { event in
            if let position = event.position { controller.seek(to: position) }
        }
        // Shown in CarPlay's Now Playing; the lock screen and Control Center don't show them.
        Self.on(center.changeShuffleModeCommand, "shuffle") { event in
            if let shuffle = event.shuffle { controller.setShuffle(shuffle) }
        }
        Self.on(center.changeRepeatModeCommand, "repeat") { event in
            if let mode = event.repeatMode { controller.setRepeat(mode) }
        }
    }

    // MediaPlayer calls these closures on its own queues. Formed in a main-actor method they would be isolated to the
    // main actor, and Swift 6 stops the app when they're called elsewhere. So they're formed here, nonisolated, and hop.

    /// Runs `action` on the main actor for each `command`, with what its event carries. Each one is logged as a notice,
    /// which the device keeps (`log collect`): a car's buttons can only be checked in the car.
    private nonisolated static func on(
        _ command: MPRemoteCommand, _ name: StaticString,
        _ action: @escaping @MainActor @Sendable (RemoteEvent) -> Void
    ) {
        command.addTarget { event in
            let remote = RemoteEvent(event)
            log.notice("Remote command: \(name, privacy: .public) \(remote.description, privacy: .public)")
            Task { @MainActor in action(remote) }
            return .success
        }
    }

    private nonisolated static let log = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "Salem", category: "playback")

    nonisolated static func artwork(_ image: ArtworkImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    /// Publishes the current track, its position and whether it plays. The system moves the position on by itself
    /// from the rate, so this runs only on changes (`PlaybackController.onChange`), not on a timer.
    func update() {
        let commands = MPRemoteCommandCenter.shared()
        commands.changeShuffleModeCommand.currentShuffleType = controller.rules.shuffle ? .items : .off
        commands.changeRepeatModeCommand.currentRepeatType = MPRepeatType(controller.rules.repeatMode)
        let center = MPNowPlayingInfoCenter.default()
        #if os(macOS)
            // There's no audio session to tell it on the Mac: without this the media keys and Control Center may not
            // reach Salem.
            center.playbackState =
                controller.queue?.current == nil ? .stopped : controller.isPlaying ? .playing : .paused
        #endif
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
        #if os(iOS)
            logRoute()  // the rate may change once playback starts
        #endif
    }

    private func staticInfo(of id: TrackID) -> [String: Any] {
        guard let track = try? database.track(id) else { return [:] }
        // Next to "Audio route": the file's rate against the route's shows whether iOS resamples (CarPlay, Bluetooth).
        // The format only, no title.
        if let format = track.format {
            Self.log.notice(
                "Track format: \(format.codec, privacy: .public) \(format.sampleRate) Hz \(format.bitDepth.map { "\($0)-bit" } ?? "lossy", privacy: .public)"
            )
        }
        var info: [String: Any] = [
            MPMediaItemPropertyPlaybackDuration: track.duration,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        info[MPMediaItemPropertyTitle] = track.title
        info[MPMediaItemPropertyArtist] = track.artist
        info[MPMediaItemPropertyAlbumTitle] = track.album
        if let id = track.artworkID, let image = ArtworkImage(contentsOfFile: artwork.url(for: id).path) {
            info[MPMediaItemPropertyArtwork] = Self.artwork(image)
        }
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
            let center = NotificationCenter.default
            let session = AVAudioSession.sharedInstance()
            // AVPlayer pauses itself when the session is interrupted (a call, an alarm); resuming is ours to do.
            // iOS 27's typed messages arrive on the main actor.
            observations = [
                center.addObserver(of: session, for: .didBecomeInactive) { [weak self] _ in
                    self?.controller.save()
                },
                center.addObserver(of: session, for: .resumptionRecommendation) { [weak self] message in
                    if message.recommendation == .shouldResume { self?.controller.play() }
                },
            ]
            // No typed message for route changes in iOS 27: the notification, delivered on the main queue.
            routeChanges = center.addObserver(
                forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
            ) {
                [weak self] _ in Task { @MainActor in self?.logRoute() }
            }
        }

        /// Logs as a notice the outputs and the rate the audio session runs at, when either changes: the format a route
        /// (CarPlay over USB or Wi-Fi, Bluetooth, the speaker) takes from the app. Its codec isn't visible to apps.
        private func logRoute() {
            let session = AVAudioSession.sharedInstance()
            let outputs = session.currentRoute.outputs.map { "\($0.portType.rawValue) (\($0.portName))" }
            let route =
                "\(outputs.joined(separator: ", ")), \(Int(session.sampleRate)) Hz, \(session.outputNumberOfChannels) channels"
            guard route != loggedRoute else { return }
            loggedRoute = route
            Self.log.notice("Audio route: \(route, privacy: .public)")
        }
    #endif
}

/// What a remote command's event carries, read where MediaPlayer calls: the event itself isn't Sendable.
struct RemoteEvent: Sendable, CustomStringConvertible {
    /// The second to go to, from a scrub.
    var position: TimeInterval?
    var shuffle: Bool?
    var repeatMode: RepeatMode?

    init(_ event: MPRemoteCommandEvent) {
        position = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime
        shuffle = (event as? MPChangeShuffleModeCommandEvent).map { $0.shuffleType.turnsShuffleOn }
        repeatMode = (event as? MPChangeRepeatModeCommandEvent).map { RepeatMode($0.repeatType) }
    }

    var description: String {
        [position.map { "at \($0) s" }, shuffle.map { $0 ? "on" : "off" }, repeatMode.map { "\($0)" }]
            .compactMap { $0 }.joined(separator: " ")
    }
}

extension MPShuffleType {
    /// Whether a request for this type turns Salem's shuffle on. CarPlay's button steps through off, items, collections
    /// (albums), and asks for the step after the one published. Salem shuffles tracks only and publishes items when on,
    /// so collections, the step after it, is off.
    var turnsShuffleOn: Bool { self == .items }
}

extension RepeatMode {
    init(_ type: MPRepeatType) {
        self =
            switch type {
            case .one: .one
            case .all: .all
            default: .off
            }
    }
}

extension MPRepeatType {
    init(_ mode: RepeatMode) {
        self =
            switch mode {
            case .off: .off
            case .one: .one
            case .all: .all
            }
    }
}
