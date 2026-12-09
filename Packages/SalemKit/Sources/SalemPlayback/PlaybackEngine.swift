import AVFoundation
import MediaToolbox

/// What an engine reports to its owner.
public enum PlaybackEvent: Equatable, Sendable {
    /// The current track ended and the upcoming one is now current.
    case advanced
    /// The current track ended with nothing queued after it. The engine is empty until the next `load`.
    case ended
    /// The current track couldn't be played (a damaged or missing file). `advanced` or `ended` follows at once, as if
    /// it had ended, but it wasn't a listen.
    case failed
    /// Playing or paused changed, by us or by the system (an interruption, headphones unplugged).
    case playingChanged
    /// The position inside the current track jumped: a seek, or the start position of a `load` reached.
    case timeJumped
}

/// The player behind `PlaybackController` (plan D2): it holds only the current track and the upcoming one, and the
/// real queue lives in `QueueState`. A protocol so the controller can be tested with a fake.
///
/// The engine *asks* for the upcoming track (`upcoming`) instead of being told: after `load`, after each advance and on
/// `refreshUpcoming()`. So it never queues a URL computed from a state that an advance already made stale.
@MainActor
public protocol PlaybackEngine: AnyObject {
    var onEvent: ((PlaybackEvent) -> Void)? { get set }
    /// The track to queue after the current one, with its volume, or nil for none.
    var upcoming: (() -> (url: URL, volume: Float)?)? { get set }
    /// True while playing or trying to (buffering); false when paused.
    var isPlaying: Bool { get }
    /// Seconds into the current track.
    var elapsed: TimeInterval { get }
    /// Replaces everything with `url`, positioned at `time`, then queues `upcoming`. Playing or paused stays as it was.
    /// `volume` (0…1) is the track's own, e.g. its ReplayGain (D12), below the system volume.
    func load(_ url: URL, volume: Float, at time: TimeInterval)
    /// Asks `upcoming` again and replaces the queued track, e.g. after shuffle or repeat changed.
    func refreshUpcoming()
    /// Reports now an advance that already happened but wasn't reported yet (its callback still waits for the main
    /// actor), so a command that follows works on the track playing.
    func settle()
    /// Changes the current track's volume while it plays.
    func setVolume(_ volume: Float)
    func play()
    func pause()
    func seek(to time: TimeInterval)
}

/// `PlaybackEngine` on AVQueuePlayer, with exact seeks: FLAC is stored as FLAC-in-MP4, so they're sample-exact (D2).
/// Observable for `isOnAirPlay` only.
@MainActor @Observable
public final class AVQueuePlayerEngine: PlaybackEngine {
    @ObservationIgnored public var onEvent: ((PlaybackEvent) -> Void)?
    @ObservationIgnored public var upcoming: (() -> (url: URL, volume: Float)?)?
    /// True while the audio goes out over AirPlay: the receiver plays the file itself and no samples reach the tap, so
    /// the visualizer shows the cover (D24). From the audio session's route: the player's `isExternalPlaybackActive`
    /// is about video, and stays false for audio.
    public private(set) var isOnAirPlay = false

    @ObservationIgnored let player = AVQueuePlayer()
    @ObservationIgnored private var current: AVPlayerItem?
    @ObservationIgnored private var next: AVPlayerItem?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private var timeJumps: (any NSObjectProtocol)?
    @ObservationIgnored private var routeChanges: (any NSObjectProtocol)?

    public init() {
        // KVO may call back on any thread: hop to the main actor. Each handler re-reads the player's state instead of
        // trusting the change it was told about, so a late or repeated callback is harmless.
        observations = [
            player.observe(\.currentItem) { [weak self] _, _ in
                Task { @MainActor in self?.syncCurrentItem() }
            },
            player.observe(\.rate) { [weak self] _, _ in
                Task { @MainActor in self?.onEvent?(.playingChanged) }
            },
        ]
        timeJumps = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.timeJumpedNotification, object: nil, queue: nil
        ) { [weak self] note in
            let item = note.object.map { ObjectIdentifier($0 as AnyObject) }
            Task { @MainActor in
                guard let self, let current = self.current, item == ObjectIdentifier(current) else { return }
                self.onEvent?(.timeJumped)
            }
        }
        #if os(iOS)
            isOnAirPlay = Self.routeIsAirPlay
            routeChanges = NotificationCenter.default.addObserver(
                forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.isOnAirPlay = Self.routeIsAirPlay }  // delivered on the main queue
            }
        #endif
    }

    #if os(iOS)
        private static var routeIsAirPlay: Bool {
            AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .airPlay }
        }
    #endif

    isolated deinit {
        timeJumps.map(NotificationCenter.default.removeObserver)
        routeChanges.map(NotificationCenter.default.removeObserver)
    }

    public var isPlaying: Bool { player.rate != 0 }

    public var elapsed: TimeInterval {
        let seconds = player.currentTime().seconds
        return seconds.isFinite ? seconds : 0
    }

    public func load(_ url: URL, volume: Float, at time: TimeInterval) {
        player.removeAllItems()
        let item = Self.item(url, volume: volume)
        player.insert(item, after: nil)
        current = item
        next = nil
        if time > 0 { seek(to: time) }
        queueUpcoming()
    }

    public func refreshUpcoming() {
        // An advance not yet handled would make `next` the playing item: handle it first (it queues afresh).
        if syncCurrentItem() { return }
        if let next { player.remove(next) }
        next = nil
        queueUpcoming()
    }

    public func settle() { syncCurrentItem() }

    public func setVolume(_ volume: Float) {
        if let tap { tap.gain = volume } else { current?.audioMix = Self.mix(volume) }
    }

    #if os(macOS)
        /// The output device's Core Audio UID, or nil for the system's output (plan D30).
        public var outputDevice: String? {
            get { player.audioOutputDeviceUniqueID }
            set { player.audioOutputDeviceUniqueID = newValue }
        }
    #endif

    /// The playing item's samples, for the visualizer (D24).
    public var tap: AudioTap? { AudioTap.of(current) }

    public func play() { player.play() }

    public func pause() { player.pause() }

    public func seek(to time: TimeInterval) {
        player.seek(
            to: CMTime(seconds: time, preferredTimescale: 1_000_000), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func queueUpcoming() {
        guard let current, let upcoming = upcoming?() else { return }
        let item = Self.item(upcoming.url, volume: upcoming.volume)
        player.insert(item, after: current)
        next = item
    }

    /// Precise timing makes a VBR MP3 seek to the exact sample (plan D26); MP4 and WAV have exact tables already, so
    /// it costs them nothing.
    static func item(_ url: URL, volume: Float) -> AVPlayerItem {
        let item = AVPlayerItem(
            asset: AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]))
        item.audioMix = mix(volume)
        return item
    }

    /// An audio mix whose tap feeds the visualizer (D24) and plays at `volume` (D12). The mix's own volume only when
    /// Media Toolbox refuses a tap: it's lost for ~20 s after the output device changes. Both only attenuate.
    static func mix(_ volume: Float) -> AVAudioMix {
        let tap = AudioTap.processor()
        // ponytail: the audio is assumed to be track 1, as the track's ID isn't known without loading the asset. True
        // of Salem's FLAC-in-MP4 (one track), of M4A files from iTunes and ffmpeg (a cover is an atom, not a track),
        // and of MP3, WAV and AIFF; audio in another track plays at full volume. Upgrade: store the audio track's ID
        // at import.
        let parameters = AVMutableAudioMixInputParameters()
        parameters.trackID = 1
        if let tap { AudioTap.of(tap).gain = volume } else if volume < 1 { parameters.setVolume(volume, at: .zero) }
        parameters.audioTapProcessor = tap
        let mix = AVMutableAudioMix()
        mix.inputParameters = [parameters]
        return mix
    }

    #if os(macOS)
        /// The output device went away mid-track (turned off, unplugged; plan D30): Core Audio stops the player, and
        /// the current and queued items fail with this status, not a damaged file's (-12848).
        /// ponytail: an undocumented status, seen on macOS 27; if it changes, a lost device skips tracks again.
        static let outputLost = -12746

        /// When `item` failed because its output went away, it waits paused at its second, on the system's output,
        /// instead of being skipped. Returns whether it did.
        private func waitAfterLosingOutput(_ item: AVPlayerItem) -> Bool {
            guard item.status == .failed,
                ((item.error as NSError?)?.userInfo[NSUnderlyingErrorKey] as? NSError)?.code == Self.outputLost,
                let url = (item.asset as? AVURLAsset)?.url
            else { return false }
            let time = item.currentTime().seconds
            player.pause()  // it still plays (rate 1) with no item, and would start the one loaded
            outputDevice = nil  // the app's route follows once Core Audio's device list changes
            // Its ReplayGain: the tap's, or the mix's volume when Media Toolbox refused a tap.
            var volume: Float = 1
            if let tap = AudioTap.of(item) {
                volume = tap.gain
            } else {
                _ = item.audioMix?.inputParameters.first?.getVolumeRamp(
                    for: .zero, startVolume: &volume, endVolume: nil, timeRange: nil)
            }
            load(url, volume: volume, at: time.isFinite ? time : 0)
            return true
        }
    #endif

    /// The current track comes from `currentItem` (D2: counting end-of-item notifications drifted in the spike).
    /// Returns whether it changed.
    @discardableResult
    private func syncCurrentItem() -> Bool {
        let item = player.currentItem
        guard item !== current else { return false }
        #if os(macOS)
            if let current, waitAfterLosingOutput(current) { return true }
        #endif
        // AVQueuePlayer moves past an item that failed as if it had ended.
        if current?.status == .failed { onEvent?(.failed) }
        // The queued track played if it's current, or if the player is done with it already: a very short one can
        // end before this runs. Then that advance is reported first, and its own end after it.
        if let next, next === item || !player.items().contains(where: { $0 === next }) {
            current = next
            self.next = nil
            onEvent?(.advanced)
            if next === item { queueUpcoming() } else { syncCurrentItem() }
            return true
        }
        current = item
        next = nil
        if item == nil { onEvent?(.ended) }
        return true
    }
}
