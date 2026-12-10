import Foundation

/// One playlist's queue (plan D10). A value: every operation returns a new state and never touches the old one.
///
/// `order` is a permutation of `trackIDs.indices`: the identity without shuffle, a random cycle with it.
/// Played tracks are `order[..<position]`; the rest of the cycle is `order[position...]`.
/// Randomness always comes from the caller's generator, so tests can replay any sequence. Functions that draw a new
/// random order take `plays` (each track's play count): empty draws every order alike; given, the least played tend to
/// come first (`PlaybackRules.leastPlayedFirst`). Every track still plays once per cycle either way.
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

    /// A queue as another device left it (plan D31).
    public init(trackIDs: [TrackID], order: [Int], position: Int, elapsed: TimeInterval) {
        (self.trackIDs, self.order, self.position, self.elapsed) = (trackIDs, order, position, elapsed)
        lastPlayed = nil
        lastPlayed = current
    }

    /// A queue at the start of its first cycle: natural order, or a random one when shuffle is on.
    public init(
        trackIDs: [TrackID], rules: PlaybackRules, plays: [TrackID: Int] = [:],
        using rng: inout some RandomNumberGenerator
    ) {
        self.trackIDs = trackIDs
        order = rules.shuffle ? Self.shuffled(trackIDs, plays: plays, using: &rng) : Array(trackIDs.indices)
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
    public func next(
        rules: PlaybackRules, plays: [TrackID: Int] = [:], using rng: inout some RandomNumberGenerator
    ) -> QueueState? {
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
                state.order = Self.shuffledCycle(trackIDs, plays: plays, avoiding: order[position], using: &rng)
            } else {
                state.order = Array(trackIDs.indices)  // an order edited in Up Next lasts one cycle (D21)
            }
        }
        state.elapsed = 0
        state.lastPlayed = state.current
        return state
    }

    /// The queue one track back, or nil when there's none before the current one (the caller restarts it).
    ///
    /// Without shuffle, repeat loops the natural order both ways: back from the first track is the last one. Repeat one
    /// does the same, as a manual skip treats it as repeat all. With shuffle, the cycle before is gone: nil.
    public func previous(rules: PlaybackRules) -> QueueState? {
        guard current != nil else { return nil }
        var state = self
        if position > 0 {
            state.position -= 1
        } else if rules.repeatMode != .off && !rules.shuffle {
            state.order = Array(trackIDs.indices)  // an order edited in Up Next lasts one cycle (D21)
            state.position = state.order.count - 1
        } else {
            return nil
        }
        state.elapsed = 0
        state.lastPlayed = state.current
        return state
    }

    /// Turns shuffle on (a new random order with the current track first, so the music doesn't jump) or off
    /// (natural order, still on the current track). The current track keeps playing: `elapsed` is unchanged.
    public func setShuffle(
        _ on: Bool, plays: [TrackID: Int] = [:], using rng: inout some RandomNumberGenerator
    ) -> QueueState {
        var state = self
        let currentIndex = order.indices.contains(position) ? order[position] : nil
        if on {
            state.order = Self.shuffled(trackIDs, plays: plays, using: &rng)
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
    /// Without shuffle it moves to the track, like tapping a row in an album; a track not in `upNext` (played, or
    /// removed from Up Next) goes back to natural order, so what follows it is what follows it in the album. With
    /// shuffle it moves the track to
    /// right after the current one and plays it, so the cycle stays a full permutation: no unplayed track is skipped.
    /// A cycle that hasn't started (on its first track, at 0 s: a new queue, a new cycle) gets the track first
    /// instead, so its first track hasn't been skipped either.
    public func jump(to track: TrackID, rules: PlaybackRules) -> QueueState? {
        guard let trackIndex = trackIDs.firstIndex(of: track), let from = order.firstIndex(of: trackIndex) else {
            return nil
        }
        var state = self
        if !rules.shuffle {
            if from < position { state.order = Array(trackIDs.indices) }
            state.position = from < position ? trackIndex : from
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

    // MARK: Up Next (plan D21)
    //
    // Edits to what's left of this cycle. Each keeps `order` a full permutation, so every track still plays once per
    // cycle, and lasts until the cycle ends.

    /// The tracks after the current one in this cycle, in the order they'll play.
    public var upNext: [TrackID] {
        guard position + 1 < order.count else { return [] }
        return order[(position + 1)...].map { trackIDs[$0] }
    }

    /// The tracks before the current one in this cycle, oldest first: played, or removed from Up Next (which counts as
    /// played, first of all).
    public var played: [TrackID] {
        order.prefix(position).map { trackIDs[$0] }
    }

    /// `items` (a playlist's tracks as a screen lists them) in the order this cycle plays them; any not in this queue
    /// (added since it was saved) last, in their order.
    public func inPlayOrder<Item>(_ items: [Item], id: (Item) -> TrackID) -> [Item] {
        let rank = Dictionary(order.enumerated().map { (trackIDs[$1], $0) }, uniquingKeysWith: { first, _ in first })
        return items.enumerated()
            .sorted { (rank[id($0.element)] ?? .max, $0.offset) < (rank[id($1.element)] ?? .max, $1.offset) }
            .map(\.element)
    }

    /// Moves the tracks at `offsets` of `upNext` to `destination`, as a `List` reorder gives them (`destination` counts
    /// the moved tracks still in place).
    public func movingUpNext(_ offsets: IndexSet, to destination: Int) -> QueueState {
        let start = position + 1
        let rest = Array(order[start...])
        let moved = offsets.map { rest[$0] }
        var kept = rest.indices.filter { !offsets.contains($0) }.map { rest[$0] }
        kept.insert(contentsOf: moved, at: destination - offsets.count(in: 0..<destination))
        var state = self
        state.order = Array(order[..<start]) + kept
        return state
    }

    /// Takes the tracks at `offsets` of `upNext` out of this cycle: they count as played, placed before what was
    /// played, so the cycle stays a full permutation (going back far enough reaches them).
    public func removingUpNext(_ offsets: IndexSet) -> QueueState {
        let start = position + 1
        let rest = Array(order[start...])
        var state = self
        state.order =
            offsets.map { rest[$0] } + order[..<start] + rest.indices.filter { !offsets.contains($0) }.map { rest[$0] }
        state.position = position + offsets.count
        return state
    }

    /// Moves `track` to right after the current one; nil if it isn't in this queue or is the current one. A track
    /// already played this cycle plays again, leaving its earlier slot, so it's still once per cycle.
    public func playingNext(_ track: TrackID) -> QueueState? {
        guard let index = trackIDs.firstIndex(of: track), let slot = order.firstIndex(of: index), slot != position
        else { return nil }
        var state = self
        state.order.remove(at: slot)
        if slot < position { state.position -= 1 }
        state.order.insert(index, at: state.position + 1)
        return state
    }

    /// The queue when you come back to its playlist: unchanged with `.resume`; with `.newCycle`, from the top
    /// (natural order), or a new random order that never starts with `lastPlayed`.
    public func reenter(
        rules: PlaybackRules, plays: [TrackID: Int] = [:], using rng: inout some RandomNumberGenerator
    ) -> QueueState {
        guard rules.onReturn == .newCycle else { return self }
        var state = self
        if rules.shuffle {
            let avoided = lastPlayed.flatMap { trackIDs.firstIndex(of: $0) }
            state.order = Self.shuffledCycle(trackIDs, plays: plays, avoiding: avoided, using: &rng)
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
    /// the unplayed part of the cycle. The same tracks change nothing, so Up Next's edits last (D21).
    public func reconcile(
        with newTrackIDs: [TrackID],
        rules: PlaybackRules,
        using rng: inout some RandomNumberGenerator
    ) -> QueueState {
        guard newTrackIDs != trackIDs else { return self }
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

    /// The queue once track `old` is known as `new`: a provisional ID becomes the SHA-256 on the track's first download
    /// (plan D25). If `new` is in the queue already (the same content at another path), the two are one track: the one
    /// first in this cycle stays, unless the other is the current one. The cycle stays a full permutation and the
    /// current track doesn't change.
    public func renaming(_ old: TrackID, to new: TrackID) -> QueueState {
        guard let oldIndex = trackIDs.firstIndex(of: old) else { return self }
        var state = self
        state.trackIDs[oldIndex] = new
        if lastPlayed == old { state.lastPlayed = new }
        guard let newIndex = trackIDs.firstIndex(of: new), let oldSlot = order.firstIndex(of: oldIndex),
            let newSlot = order.firstIndex(of: newIndex)
        else { return state }
        let keepsOld = oldSlot == position || (newSlot != position && oldSlot < newSlot)
        let (dropped, droppedSlot) = keepsOld ? (newIndex, newSlot) : (oldIndex, oldSlot)
        state.trackIDs.remove(at: dropped)
        state.order.remove(at: droppedSlot)
        state.order = state.order.map { $0 > dropped ? $0 - 1 : $0 }
        if droppedSlot < position { state.position -= 1 }
        return state
    }

    /// A random order of the indices of `trackIDs` whose first one isn't `avoided`, unless there's only one.
    /// `shuffled`, then, when needed, the avoided track moved to a random later slot: the others keep their drawn
    /// order, so the first is still drawn by weight (a swap would put any track first, the most played as likely).
    static func shuffledCycle(
        _ trackIDs: [TrackID],
        plays: [TrackID: Int],
        avoiding avoided: Int?,
        using rng: inout some RandomNumberGenerator
    ) -> [Int] {
        var order = shuffled(trackIDs, plays: plays, using: &rng)
        if order.count > 1, order[0] == avoided {
            let first = order.removeFirst()
            order.insert(first, at: Int.random(in: 1...order.count, using: &rng))
        }
        return order
    }

    /// A random order of the indices of `trackIDs`. Without `plays`, every order is as likely (Fisher–Yates, the
    /// standard library's `shuffled`). With them, a weighted random order (Efraimidis–Spirakis): each track draws
    /// `u^(1/w)` for a uniform `u` and goes by it, highest first, with weight `w = 1 / (1 + its plays above the least
    /// played's)`. A track never played comes before one played 9 times more in ~91% of orders (`1 / (1 + 1/10)`).
    /// Compared as `log(u) / w`, the same order without `u^(1+plays)` rounding to 0.
    static func shuffled(
        _ trackIDs: [TrackID],
        plays: [TrackID: Int],
        using rng: inout some RandomNumberGenerator
    ) -> [Int] {
        guard !plays.isEmpty else { return trackIDs.indices.shuffled(using: &rng) }
        let fewest = trackIDs.map { plays[$0, default: 0] }.min() ?? 0
        let keys = trackIDs.map { id in
            let u = 1 - Double.random(in: 0..<1, using: &rng)  // in (0, 1]: log(u) is finite
            return Double(1 + plays[id, default: 0] - fewest) * log(u)
        }
        return trackIDs.indices.sorted { keys[$0] > keys[$1] }
    }
}
