import Foundation
import Observation
import SalemCore

/// Plays one queue (`QueueState`, plan D10) through a `PlaybackEngine`. The UI and the system controls go through it.
///
/// It keeps the state after the current track (`upcoming`), computed once, so the track the engine queued is exactly
/// the one the queue moves to: at the end of a shuffled cycle, computing it twice would shuffle twice.
@MainActor @Observable
public final class PlaybackController {
    public private(set) var source: PlaylistSource?
    public private(set) var rules = PlaybackRules()
    /// Nil until something is played.
    public private(set) var queue: QueueState?
    public private(set) var isPlaying = false

    @ObservationIgnored private var upcoming: QueueState?
    @ObservationIgnored private let engine: any PlaybackEngine
    @ObservationIgnored private let trackURL: (TrackID) -> URL?
    @ObservationIgnored private var rng: any RandomNumberGenerator

    /// `trackURL` finds a track's file; nil if it's gone from the library.
    public init(
        engine: any PlaybackEngine, trackURL: @escaping (TrackID) -> URL?,
        rng: any RandomNumberGenerator = SystemRandomNumberGenerator()
    ) {
        self.engine = engine
        self.trackURL = trackURL
        self.rng = rng
        engine.upcoming = { [unowned self] in upcoming?.current.flatMap(trackURL) }
        engine.onEvent = { [unowned self] in handle($0) }
    }

    /// Seconds into the current track. Not observed: a view that shows it refreshes on a timer.
    public var elapsed: TimeInterval { engine.elapsed }

    /// Starts `trackIDs` (in their natural order) as a new queue, from `track` or from the top.
    public func play(_ trackIDs: [TrackID], from source: PlaylistSource, startingAt track: TrackID? = nil) {
        self.source = source
        let fresh = QueueState(trackIDs: trackIDs, rules: rules, using: &rng)
        load(track.flatMap { fresh.jump(to: $0, rules: rules) } ?? fresh, playing: true)
    }

    /// Plays `track` from the current queue now (D10 `jump`: with shuffle, nothing unplayed is skipped).
    public func jump(to track: TrackID) {
        guard let state = queue?.jump(to: track, rules: rules) else { return }
        load(state, playing: true)
    }

    public func play() {
        engine.play()
    }

    public func pause() {
        engine.pause()
    }

    public func togglePlayPause() {
        engine.isPlaying ? engine.pause() : engine.play()
    }

    /// Next track. Repeat one doesn't hold a manual skip: it moves on as repeat all would, and stays on. At the end of
    /// the queue with repeat off it stops, as when the last track ends.
    public func next() {
        guard let queue else { return }
        let state = rules.repeatMode == .one ? queue.next(rules: rules.repeat(.all), using: &rng) : upcoming
        guard let state else { return stop() }
        load(state, playing: engine.isPlaying)
    }

    /// Restarts the current track after its first 3 seconds (or at the top of the queue); before that, goes back one.
    public func previous() {
        guard let queue else { return }
        if engine.elapsed > 3 || queue.position == 0 {
            engine.seek(to: 0)
        } else {
            load(queue.previous(), playing: engine.isPlaying)
        }
    }

    public func seek(to time: TimeInterval) {
        engine.seek(to: time)
    }

    public func setShuffle(_ on: Bool) {
        guard on != rules.shuffle else { return }
        rules.shuffle = on
        queue = queue?.setShuffle(on, using: &rng)
        refreshUpcoming()
    }

    public func setRepeat(_ mode: RepeatMode) {
        rules.repeatMode = mode
        refreshUpcoming()
    }

    // MARK: Internals

    private func load(_ state: QueueState, playing: Bool) {
        guard let track = state.current, let url = trackURL(track) else { return }
        queue = state
        upcoming = state.next(rules: rules, using: &rng)
        engine.load(url, at: state.elapsed)
        playing ? engine.play() : engine.pause()
    }

    private func refreshUpcoming() {
        upcoming = queue?.next(rules: rules, using: &rng)
        engine.refreshUpcoming()
    }

    /// End of the queue: back to the start of a new cycle (reshuffled, not starting with the track just played), paused.
    private func stop() {
        guard let state = queue?.next(rules: rules.repeat(.all), using: &rng) else { return }
        engine.pause()
        load(state, playing: false)
    }

    private func handle(_ event: PlaybackEvent) {
        switch event {
        case .advanced:
            queue = upcoming
            upcoming = queue?.next(rules: rules, using: &rng)
        case .ended:
            stop()
        case .playingChanged:
            isPlaying = engine.isPlaying
        }
    }
}

extension PlaybackRules {
    fileprivate func `repeat`(_ mode: RepeatMode) -> PlaybackRules {
        var rules = self
        rules.repeatMode = mode
        return rules
    }
}
