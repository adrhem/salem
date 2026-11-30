import Foundation

/// One playlist's queue (plan D10). A value: every operation returns a new state and never touches the old one.
///
/// `order` is a permutation of `trackIDs.indices`: the identity without shuffle, a random cycle with it.
/// Played tracks are `order[..<position]`; the rest of the cycle is `order[position...]`.
/// Randomness always comes from the caller's generator, so tests can replay any sequence.
public struct QueueState: Codable, Equatable, Sendable {
    /// Natural order: folder order, or disc and track number. No duplicates.
    public var trackIDs: [TrackID]
    /// Permutation of indices into `trackIDs`: the play order of the current cycle.
    public var order: [Int]
    /// Index into `order` of the current track.
    public var position: Int
    /// The last track handed to playback. Usually `current`; it differs after `reconcile` removes the current track.
    public var lastPlayed: TrackID?
    /// Seconds into the current track.
    public var elapsed: TimeInterval

    /// A queue at the start of its first cycle: natural order, or a random one when shuffle is on.
    public init(trackIDs: [TrackID], rules: PlaybackRules, using rng: inout some RandomNumberGenerator) {
        self.trackIDs = trackIDs
        order = rules.shuffle ? trackIDs.indices.shuffled(using: &rng) : Array(trackIDs.indices)
        position = 0
        elapsed = 0
        lastPlayed = nil
        lastPlayed = current
    }

    /// The current track; nil for an empty queue (or a corrupted saved state).
    public var current: TrackID? {
        guard order.indices.contains(position), trackIDs.indices.contains(order[position]) else { return nil }
        return trackIDs[order[position]]
    }

    /// The queue once the current track ends, or nil when playback stops (end of the queue with repeat off).
    ///
    /// With shuffle + repeat all, each cycle is a new random order whose first track is never the one that just
    /// played (unavoidable with a single track).
    public func next(rules: PlaybackRules, using rng: inout some RandomNumberGenerator) -> QueueState? {
        guard current != nil else { return nil }
        var state = self
        if rules.repeatMode == .one {
            // Same track again.
        } else if position + 1 < order.count {
            state.position += 1
        } else if rules.repeatMode == .off {
            return nil
        } else {
            state.position = 0
            if rules.shuffle {
                state.order = Self.shuffledCycle(count: order.count, avoiding: order[position], using: &rng)
            }
        }
        state.elapsed = 0
        state.lastPlayed = state.current
        return state
    }

    /// The queue one track back. At the start of a cycle it stays on the first track (it restarts it).
    public func previous() -> QueueState {
        var state = self
        state.position = max(position - 1, 0)
        state.elapsed = 0
        state.lastPlayed = state.current
        return state
    }

    /// Turns shuffle on (a new random order with the current track first, so the music doesn't jump) or off
    /// (natural order, still on the current track). The current track keeps playing: `elapsed` is unchanged.
    public func setShuffle(_ on: Bool, using rng: inout some RandomNumberGenerator) -> QueueState {
        var state = self
        let currentIndex = order.indices.contains(position) ? order[position] : nil
        if on {
            state.order = trackIDs.indices.shuffled(using: &rng)
            if let currentIndex, let i = state.order.firstIndex(of: currentIndex) {
                state.order.swapAt(0, i)
            }
            state.position = 0
        } else {
            state.order = Array(trackIDs.indices)
            state.position = currentIndex ?? 0
        }
        return state
    }

    /// Plays `track` now, or returns nil if it isn't in this queue.
    ///
    /// Without shuffle it moves to the track, like tapping a row in an album. With shuffle it moves the track to
    /// right after the current one and plays it, so the cycle stays a full permutation: no unplayed track is skipped.
    /// A cycle that hasn't started (on its first track, at 0 s: a new queue, a new cycle) gets the track first
    /// instead, so its first track hasn't been skipped either.
    public func jump(to track: TrackID, rules: PlaybackRules) -> QueueState? {
        guard let trackIndex = trackIDs.firstIndex(of: track), let from = order.firstIndex(of: trackIndex) else {
            return nil
        }
        var state = self
        if !rules.shuffle {
            state.position = from
        } else if from != position {
            state.order.remove(at: from)
            let hasStarted = position > 0 || elapsed > 0
            // After the removal, the current track sits at `position - 1` if the jumped-to track was before it.
            let to = !hasStarted ? 0 : from < position ? position : position + 1
            state.order.insert(trackIndex, at: to)
            state.position = to
        }
        state.elapsed = 0
        state.lastPlayed = track
        return state
    }

    /// The queue when you come back to its playlist: unchanged with `.resume`; with `.newCycle`, from the top
    /// (natural order), or a new random order that never starts with `lastPlayed`.
    public func reenter(rules: PlaybackRules, using rng: inout some RandomNumberGenerator) -> QueueState {
        guard rules.onReturn == .newCycle else { return self }
        var state = self
        if rules.shuffle {
            let avoided = lastPlayed.flatMap { trackIDs.firstIndex(of: $0) }
            state.order = Self.shuffledCycle(count: trackIDs.count, avoiding: avoided, using: &rng)
        } else {
            state.order = Array(trackIDs.indices)
        }
        state.position = 0
        state.elapsed = 0
        state.lastPlayed = state.current
        return state
    }

    /// The queue after a sync changed the playlist's tracks. `newTrackIDs` is the new natural order.
    ///
    /// Removed tracks leave the order. If the current track was removed, playback continues at the next surviving
    /// one (from the top if none is left). New tracks join in natural order, or, with shuffle, at random positions in
    /// the unplayed part of the cycle.
    public func reconcile(
        with newTrackIDs: [TrackID],
        rules: PlaybackRules,
        using rng: inout some RandomNumberGenerator
    ) -> QueueState {
        let newIndex = Dictionary(newTrackIDs.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        // The old play order in new indices; removed tracks drop out.
        let survivors = order.compactMap { newIndex[trackIDs[$0]] }
        // Survivors already played: the slot of the current track, or of the next survivor if it was removed.
        let played = order.prefix(position).count { newIndex[trackIDs[$0]] != nil }
        let currentSurvives = current.map { newIndex[$0] != nil } ?? false

        var state = self
        state.trackIDs = newTrackIDs
        if rules.shuffle {
            state.order = survivors
            let firstUnplayed = currentSurvives ? played + 1 : played
            let kept = Set(survivors)
            for index in newTrackIDs.indices where !kept.contains(index) {
                state.order.insert(index, at: Int.random(in: firstUnplayed...state.order.count, using: &rng))
            }
            state.position = played
        } else {
            state.order = Array(newTrackIDs.indices)
            state.position = survivors.indices.contains(played) ? survivors[played] : 0
        }
        if !state.order.indices.contains(state.position) {
            state.position = 0
        }
        if !currentSurvives {
            state.elapsed = 0
        }
        return state
    }

    /// A random order of `count` indices whose first one isn't `avoided`, unless `count == 1`.
    /// Fisher–Yates (the standard library's `shuffle`), then a swap with a random later slot when needed; the first
    /// track stays uniform over the others.
    static func shuffledCycle(
        count: Int,
        avoiding avoided: Int?,
        using rng: inout some RandomNumberGenerator
    ) -> [Int] {
        var order = (0..<count).shuffled(using: &rng)
        if count > 1, order[0] == avoided {
            order.swapAt(0, Int.random(in: 1..<count, using: &rng))
        }
        return order
    }
}
