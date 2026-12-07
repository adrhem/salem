import Foundation
import Testing

@testable import SalemCore

private func ids(_ count: Int) -> [TrackID] {
    (0..<count).map { "t\($0)" }
}

/// Every track of the queue in play order, from the current one to the end of the cycle.
private func remaining(_ state: QueueState) -> [TrackID] {
    state.order[state.position...].map { state.trackIDs[$0] }
}

@Suite struct QueueStateTests {
    let natural = PlaybackRules()
    let shuffled = PlaybackRules(shuffle: true)

    @Test func playsInNaturalOrderAndStopsAtTheEndWithRepeatOff() throws {
        var rng = SplitMix64(seed: 1)
        var state = QueueState(trackIDs: ids(3), rules: natural, using: &rng)
        #expect(state.current == "t0")
        #expect(state.lastPlayed == "t0")
        state = try #require(state.next(rules: natural, using: &rng))
        state = try #require(state.next(rules: natural, using: &rng))
        #expect(state.current == "t2")
        #expect(state.next(rules: natural, using: &rng) == nil)
    }

    @Test func repeatAllWithoutShuffleGoesBackToTheStart() throws {
        let rules = PlaybackRules(repeatMode: .all)
        var rng = SplitMix64(seed: 1)
        var state = QueueState(trackIDs: ids(2), rules: rules, using: &rng)
        state = try #require(state.next(rules: rules, using: &rng))
        state = try #require(state.next(rules: rules, using: &rng))
        #expect(state.current == "t0")
        #expect(state.order == [0, 1])
    }

    @Test func repeatOneReplaysTheSameTrackFromZero() throws {
        let rules = PlaybackRules(repeatMode: .one)
        var rng = SplitMix64(seed: 1)
        var state = QueueState(trackIDs: ids(3), rules: rules, using: &rng)
        state.elapsed = 42
        let again = try #require(state.next(rules: rules, using: &rng))
        #expect(again.current == "t0")
        #expect(again.elapsed == 0)
    }

    @Test func emptyQueueHasNothingToPlay() {
        var rng = SplitMix64(seed: 1)
        let state = QueueState(trackIDs: [], rules: shuffled, using: &rng)
        #expect(state.current == nil)
        #expect(state.next(rules: PlaybackRules(shuffle: true, repeatMode: .all), using: &rng) == nil)
        #expect(state.previous(rules: PlaybackRules(repeatMode: .all)) == nil)
        #expect(state.jump(to: "t0", rules: shuffled) == nil)
    }

    @Test func previousStepsBackAndHasNothingBeforeTheFirstTrack() throws {
        var rng = SplitMix64(seed: 1)
        var state = QueueState(trackIDs: ids(3), rules: natural, using: &rng)
        state = try #require(state.next(rules: natural, using: &rng))
        state.elapsed = 10
        state = try #require(state.previous(rules: natural))
        #expect(state.current == "t0")
        #expect(state.elapsed == 0)
        #expect(state.previous(rules: natural) == nil)  // the caller restarts it
    }

    /// Without shuffle, repeat loops the natural order both ways: back from the first track is the last one. Repeat one
    /// does the same, as a manual skip treats it as repeat all. With shuffle, the cycle before is gone.
    @Test func previousFromTheFirstTrackLoopsToTheLastWithRepeat() throws {
        var rng = SplitMix64(seed: 1)
        let state = QueueState(trackIDs: ids(3), rules: natural, using: &rng)
        for mode in [RepeatMode.all, .one] {
            let back = try #require(state.previous(rules: PlaybackRules(repeatMode: mode)))
            #expect(back.current == "t2" && back.upNext.isEmpty && back.lastPlayed == "t2")
        }
        let reordered = state.movingUpNext([1], to: 0)  // an Up Next edit lasts its cycle (D21)
        #expect(reordered.previous(rules: PlaybackRules(repeatMode: .all))?.order == [0, 1, 2])
        let shuffledQueue = QueueState(trackIDs: ids(3), rules: shuffled, using: &rng)
        #expect(shuffledQueue.previous(rules: PlaybackRules(shuffle: true, repeatMode: .all)) == nil)
    }

    @Test(arguments: 0..<50 as Range<UInt64>)
    func shuffleOnKeepsTheCurrentTrackAndItsElapsedTime(seed: UInt64) throws {
        var rng = SplitMix64(seed: seed)
        var state = QueueState(trackIDs: ids(10), rules: natural, using: &rng)
        state = try #require(state.jump(to: "t4", rules: natural))
        state.elapsed = 30
        let on = state.setShuffle(true, using: &rng)
        #expect(on.current == "t4")
        #expect(on.position == 0)
        #expect(on.elapsed == 30)
        #expect(on.order.sorted() == Array(0..<10))
    }

    @Test func shuffleOffReturnsToNaturalOrderOnTheSameTrack() throws {
        var rng = SplitMix64(seed: 7)
        var state = QueueState(trackIDs: ids(10), rules: shuffled, using: &rng)
        state = try #require(state.next(rules: shuffled, using: &rng))
        let current = state.current
        let off = state.setShuffle(false, using: &rng)
        #expect(off.order == Array(0..<10))
        #expect(off.current == current)
    }

    @Test func jumpWithoutShuffleMovesToTheTrack() throws {
        var rng = SplitMix64(seed: 1)
        let state = QueueState(trackIDs: ids(5), rules: natural, using: &rng)
        let jumped = try #require(state.jump(to: "t3", rules: natural))
        #expect(jumped.position == 3)
        #expect(jumped.order == Array(0..<5))
        #expect(jumped.lastPlayed == "t3")
        #expect(state.jump(to: "missing", rules: natural) == nil)
    }

    @Test(arguments: 0..<50 as Range<UInt64>)
    func jumpWithShuffleSkipsNoUnplayedTrack(seed: UInt64) throws {
        var rng = SplitMix64(seed: seed)
        var state = QueueState(trackIDs: ids(10), rules: shuffled, using: &rng)
        for _ in 0..<4 {
            state = try #require(state.next(rules: shuffled, using: &rng))
        }
        let current = try #require(state.current)
        // Any track: played earlier in the cycle, the current one, or still to come.
        let targetIndex = state.order[Int(seed) % 10]
        let target = state.trackIDs[targetIndex]
        let jumped = try #require(state.jump(to: target, rules: shuffled))

        #expect(jumped.current == target)
        #expect(jumped.order.sorted() == Array(0..<10))
        // Everything that hadn't played yet still comes after the jumped-to track.
        let unplayed = Set(remaining(state)).subtracting([target, current])
        #expect(unplayed == Set(remaining(jumped).dropFirst()))
        // Already played: what had played before, plus the track we were on, in the same order.
        let played = state.order[...state.position].filter { $0 != targetIndex }
        #expect(Array(jumped.order[..<jumped.position]) == played)
    }

    @Test(arguments: 0..<50 as Range<UInt64>)
    func jumpWithShuffleIntoACycleThatHasntStartedStillPlaysEveryTrack(seed: UInt64) throws {
        var rng = SplitMix64(seed: seed)
        let state = QueueState(trackIDs: ids(10), rules: shuffled, using: &rng)
        let target = state.trackIDs[state.order[1 + Int(seed) % 9]]  // any track but the first
        var queue = state.jump(to: target, rules: shuffled)
        var played: [TrackID] = []
        while let current = queue?.current {
            played.append(current)
            queue = queue?.next(rules: shuffled, using: &rng)
        }
        #expect(played.first == target && played.sorted() == ids(10).sorted())
    }

    @Test func reenterWithResumeKeepsEverything() throws {
        let rules = PlaybackRules(shuffle: true, onReturn: .resume)
        var rng = SplitMix64(seed: 3)
        var state = QueueState(trackIDs: ids(10), rules: rules, using: &rng)
        state = try #require(state.next(rules: rules, using: &rng))
        state.elapsed = 75.5
        #expect(state.reenter(rules: rules, using: &rng) == state)
    }

    @Test(arguments: 0..<200 as Range<UInt64>)
    func reenterWithNewCycleNeverStartsWithTheLastPlayedTrack(seed: UInt64) throws {
        let rules = PlaybackRules(shuffle: true, onReturn: .newCycle)
        var rng = SplitMix64(seed: seed)
        var state = QueueState(trackIDs: ids(3), rules: rules, using: &rng)
        state = try #require(state.next(rules: rules, using: &rng))
        state.elapsed = 12
        let back = state.reenter(rules: rules, using: &rng)
        #expect(back.current != state.lastPlayed)
        #expect(back.position == 0)
        #expect(back.elapsed == 0)
        #expect(back.order.sorted() == [0, 1, 2])
    }

    @Test func reenterWithNewCycleWithoutShuffleStartsFromTheTop() throws {
        let rules = PlaybackRules(onReturn: .newCycle)
        var rng = SplitMix64(seed: 1)
        var state = QueueState(trackIDs: ids(3), rules: rules, using: &rng)
        state = try #require(state.next(rules: rules, using: &rng))
        #expect(state.reenter(rules: rules, using: &rng).current == "t0")
    }

    @Test func reconcileWithoutShuffleKeepsTheCurrentTrackAndItsTime() throws {
        var rng = SplitMix64(seed: 1)
        var state = try #require(
            QueueState(trackIDs: ids(5), rules: natural, using: &rng).jump(to: "t3", rules: natural))
        state.elapsed = 20
        let synced = state.reconcile(with: ["t0", "new", "t3", "t4"], rules: natural, using: &rng)
        #expect(synced.current == "t3")
        #expect(synced.position == 2)
        #expect(synced.elapsed == 20)
        #expect(synced.order == [0, 1, 2, 3])
    }

    /// A provisional ID becomes the SHA-256 (plan D25): the same queue under the new name, current and last played
    /// included; a track not in the queue changes nothing.
    @Test func renamingKeepsTheQueue() throws {
        var rng = SplitMix64(seed: 1)
        var state = try #require(
            QueueState(trackIDs: ids(4), rules: shuffled, using: &rng).jump(to: "t2", rules: shuffled))
        state.elapsed = 20
        let renamed = state.renaming("t2", to: "sha")
        #expect(renamed.current == "sha" && renamed.lastPlayed == "sha" && renamed.elapsed == 20)
        #expect(renamed.order == state.order && renamed.position == state.position)
        #expect(renamed.trackIDs == state.trackIDs.map { $0 == "t2" ? "sha" : $0 })
        #expect(state.renaming("other", to: "sha") == state)
    }

    /// Two paths with the same content become one track: the one first in the cycle stays, or the current one.
    @Test func renamingToATrackInTheQueueKeepsOne() throws {
        var rng = SplitMix64(seed: 1)
        let start = QueueState(trackIDs: ids(4), rules: natural, using: &rng)
        // t1 comes first in the cycle: t2 leaves.
        let merged = start.renaming("t2", to: "t1")
        #expect(merged.trackIDs == ["t0", "t1", "t3"] && merged.order == [0, 1, 2] && merged.current == "t0")

        // t2 is playing, t0 played before it: t0 leaves, and t2 (now t0) still plays, then t3.
        let playing = try #require(start.jump(to: "t2", rules: natural))
        let kept = playing.renaming("t2", to: "t0")
        #expect(kept.trackIDs == ["t1", "t0", "t3"] && kept.order == [0, 1, 2])
        #expect(kept.current == "t0" && kept.position == 1)
        #expect(kept.next(rules: natural, using: &rng)?.current == "t3")
    }

    /// A custom playlist reordered while it plays: without shuffle, the queue takes the new order and stays on the
    /// track; with shuffle, it keeps its shuffled order.
    @Test func reconcileFollowsAReorder() throws {
        var rng = SplitMix64(seed: 1)
        var state = try #require(
            QueueState(trackIDs: ids(4), rules: natural, using: &rng).jump(to: "t1", rules: natural))
        state.elapsed = 20
        let reordered = state.reconcile(with: ["t3", "t1", "t0", "t2"], rules: natural, using: &rng)
        #expect(reordered.current == "t1" && reordered.elapsed == 20)
        #expect(reordered.next(rules: natural, using: &rng)?.current == "t0")

        let shuffled = PlaybackRules(shuffle: true)
        let playing = QueueState(trackIDs: ids(4), rules: shuffled, using: &rng)
        let playOrder = playing.order.map { playing.trackIDs[$0] }
        let after = playing.reconcile(with: ["t3", "t1", "t0", "t2"], rules: shuffled, using: &rng)
        #expect(after.order.map { after.trackIDs[$0] } == playOrder && after.current == playing.current)
    }

    @Test func reconcileWithoutShuffleMovesOnWhenTheCurrentTrackIsRemoved() throws {
        var rng = SplitMix64(seed: 1)
        var state = try #require(
            QueueState(trackIDs: ids(5), rules: natural, using: &rng).jump(to: "t2", rules: natural))
        state.elapsed = 20
        let synced = state.reconcile(with: ["t0", "t1", "t3", "t4", "new"], rules: natural, using: &rng)
        #expect(synced.current == "t3")
        #expect(synced.elapsed == 0)
        #expect(synced.lastPlayed == "t2")
        // Nothing survives after the removed current track: back to the top.
        let last = try #require(state.jump(to: "t4", rules: natural))
        #expect(last.reconcile(with: ["t0", "t1"], rules: natural, using: &rng).current == "t0")
    }

    @Test(arguments: 0..<50 as Range<UInt64>)
    func reconcileWithShuffleAddsNewTracksToTheUnplayedPart(seed: UInt64) throws {
        var rng = SplitMix64(seed: seed)
        var state = QueueState(trackIDs: ids(10), rules: shuffled, using: &rng)
        for _ in 0..<4 {
            state = try #require(state.next(rules: shuffled, using: &rng))
        }
        let current = try #require(state.current)
        let played = state.order[..<state.position].map { state.trackIDs[$0] }
        let unplayed = remaining(state).dropFirst()
        // Remove one played and one unplayed track; add three.
        let removed: Set = [played[0], unplayed.first!]
        let newIDs = ids(10).filter { !removed.contains($0) } + ["a", "b", "c"]

        let synced = state.reconcile(with: newIDs, rules: shuffled, using: &rng)

        #expect(synced.current == current)
        #expect(synced.order.sorted() == Array(newIDs.indices))
        #expect(synced.order[..<synced.position].map { newIDs[$0] } == Array(played.dropFirst()))
        #expect(Set(remaining(synced).dropFirst()) == Set(unplayed.dropFirst()).union(["a", "b", "c"]))
    }

    /// D10's property: with shuffle + repeat all, 1,000 consecutive cycles are each a full permutation, and none
    /// starts with the track that ended the previous one (except with one track, where a repeat is unavoidable).
    @Test(arguments: [1, 2, 3, 10, 50])
    func shuffleRepeatAllCyclesAreFreshPermutations(count: Int) throws {
        let rules = PlaybackRules(shuffle: true, repeatMode: .all)
        var rng = SplitMix64(seed: UInt64(count))
        var state = QueueState(trackIDs: ids(count), rules: rules, using: &rng)
        var cycles: [[TrackID]] = []
        for _ in 0..<1_000 {
            var cycle: [TrackID] = []
            for _ in 0..<count {
                cycle.append(try #require(state.current))
                state = try #require(state.next(rules: rules, using: &rng))
            }
            #expect(cycle.sorted() == ids(count).sorted())
            if count > 1, let previous = cycles.last {
                #expect(cycle.first != previous.last)
            }
            cycles.append(cycle)
        }
        if count >= 3 {
            #expect(Set(cycles).count > 1, "each cycle is a new random order, not the same one again")
        }
    }
}

/// Up Next (plan D21): edits to the rest of the cycle, which stays a full permutation and lasts one cycle.
struct UpNextTests {
    let natural = PlaybackRules()

    /// On t1 of t0…t5: up next is t2…t5.
    private func playingT1() throws -> QueueState {
        var rng = SplitMix64(seed: 1)
        return try #require(QueueState(trackIDs: ids(6), rules: natural, using: &rng).jump(to: "t1", rules: natural))
    }

    private func isPermutation(_ state: QueueState) -> Bool {
        state.order.sorted() == Array(state.trackIDs.indices)
    }

    @Test func movingReordersOnlyWhatsLeft() throws {
        let state = try playingT1()
        #expect(state.upNext == ["t2", "t3", "t4", "t5"])
        let moved = state.movingUpNext([3], to: 0)
        #expect(moved.upNext == ["t5", "t2", "t3", "t4"] && moved.current == "t1" && isPermutation(moved))
        let twoDown = moved.movingUpNext([0, 1], to: 4)  // t5 and t2 to the end
        #expect(twoDown.upNext == ["t3", "t4", "t5", "t2"] && isPermutation(twoDown))
    }

    @Test func aRemovedTrackDoesntPlayThisCycle() throws {
        var rng = SplitMix64(seed: 1)
        var state = try playingT1().removingUpNext([1])  // t3
        #expect(state.upNext == ["t2", "t4", "t5"] && state.current == "t1" && isPermutation(state))
        #expect(state.played == ["t3", "t0"])  // removed counts as played, before what was played
        var played: [TrackID] = []
        while let next = state.next(rules: natural, using: &rng) {
            state = next
            played.append(next.current ?? "")
        }
        #expect(played == ["t2", "t4", "t5"])
    }

    @Test func playNextMovesATrackRightAfterTheCurrentOne() throws {
        let state = try playingT1()
        #expect(state.playingNext("t4")?.upNext == ["t4", "t2", "t3", "t5"])
        let again = try #require(state.playingNext("t0"))  // played already: it plays again, once in the cycle
        #expect(again.current == "t1" && again.upNext == ["t0", "t2", "t3", "t4", "t5"] && isPermutation(again))
        #expect(state.playingNext("t1") == nil && state.playingNext("nope") == nil)
    }

    @Test func editsSurviveAReconcileWithTheSameTracks() throws {
        var rng = SplitMix64(seed: 1)
        let edited = try playingT1().removingUpNext([1]).movingUpNext([2], to: 0)
        #expect(edited.upNext == ["t5", "t2", "t4"])
        #expect(edited.reconcile(with: ids(6), rules: natural, using: &rng) == edited)
    }

    @Test func tappingARemovedTrackGoesBackToNaturalOrder() throws {
        var rng = SplitMix64(seed: 1)
        let removed = try playingT1().removingUpNext([1])  // t3
        let jumped = try #require(removed.jump(to: "t3", rules: natural))
        #expect(jumped.current == "t3" && jumped.upNext == ["t4", "t5"] && isPermutation(jumped))
        #expect(jumped.next(rules: natural, using: &rng)?.current == "t4")
    }

    // MARK: Least played first (Phase 10)

    @Test(arguments: [1, 2, 10, 50])
    func weightedCyclesAreStillFreshPermutations(count: Int) throws {
        var rng = SplitMix64(seed: UInt64(count))
        let tracks = ids(count)
        let plays = Dictionary(uniqueKeysWithValues: tracks.enumerated().map { ($1, $0 % 7) })
        let rules = PlaybackRules(shuffle: true, repeatMode: .all, leastPlayedFirst: true)
        var state = QueueState(trackIDs: tracks, rules: rules, plays: plays, using: &rng)
        var previous: [TrackID] = []
        for _ in 0..<200 {
            var cycle: [TrackID] = []
            for _ in 0..<count {
                cycle.append(try #require(state.current))
                state = try #require(state.next(rules: rules, plays: plays, using: &rng))
            }
            #expect(cycle.sorted() == tracks.sorted())
            if count > 1, let last = previous.last { #expect(cycle.first != last) }
            previous = cycle
        }
    }

    /// One track never played among nine played 9 times: first in ~1/1.9 of the orders (10% evenly), and earlier
    /// on average. Counts relative to the least played: all played alike is an even shuffle.
    @Test func theLeastPlayedTendToComeFirst() {
        var rng = SplitMix64(seed: 42)
        let tracks = ids(10)
        var plays = Dictionary(uniqueKeysWithValues: tracks.map { ($0, 9) })
        plays["t3"] = 0
        var first = 0
        var position = 0
        for _ in 0..<2_000 {
            let order = QueueState.shuffled(tracks, plays: plays, using: &rng)
            if order[0] == 3 { first += 1 }
            position += order.firstIndex(of: 3) ?? 0
        }
        #expect((900...1_200).contains(first))  // ~1,053
        #expect(Double(position) / 2_000 < 1.5)  // 4.5 evenly

        let even = Dictionary(uniqueKeysWithValues: tracks.map { ($0, 20) })
        first = 0
        for _ in 0..<2_000 where QueueState.shuffled(tracks, plays: even, using: &rng)[0] == 3 { first += 1 }
        #expect((140...260).contains(first))  // ~200
    }

    /// Rules saved before Phase 10 have no `leastPlayedFirst`: they read it as off.
    @Test func rulesSavedBeforeLeastPlayedFirstStillDecode() throws {
        let saved = #"{"shuffle":true,"repeatMode":"all","onReturn":"resume","includeSubfolders":false}"#
        let rules = try JSONDecoder().decode(PlaybackRules.self, from: Data(saved.utf8))
        #expect(rules == PlaybackRules(shuffle: true, repeatMode: .all, includeSubfolders: false))
    }

    /// The track that ended the cycle can't start the next one; the next least played takes its place. t0 (avoided)
    /// and t1 never played, eight others 9 times: t1 first in ~56% of the cycles (~40% if any track could take it).
    @Test func avoidingTheLastTrackKeepsTheWeight() {
        var rng = SplitMix64(seed: 7)
        let tracks = ids(10)
        var plays = Dictionary(uniqueKeysWithValues: tracks.map { ($0, 9) })
        (plays["t0"], plays["t1"]) = (0, 0)
        var first = 0
        for _ in 0..<2_000 {
            let order = QueueState.shuffledCycle(tracks, plays: plays, avoiding: 0, using: &rng)
            if order[0] == 1 { first += 1 }
        }
        #expect((1_000...1_220).contains(first))  // ~1,111
    }

    @Test func listsItemsInPlayOrderWithNewOnesLast() throws {
        let edited = try playingT1().movingUpNext([3], to: 0)  // t0 played, t1 playing, then t5 t2 t3 t4
        let items = ["new", "t5", "t4", "t3", "t2", "t1", "t0"]
        #expect(edited.inPlayOrder(items, id: { $0 }) == ["t0", "t1", "t5", "t2", "t3", "t4", "new"])
    }

    @Test func editsLastOneCycle() throws {
        var rng = SplitMix64(seed: 1)
        var state = try playingT1().movingUpNext([3], to: 0)
        for _ in 0..<5 { state = try #require(state.next(rules: PlaybackRules(repeatMode: .all), using: &rng)) }
        #expect(state.position == 0 && state.order == Array(0..<6))  // the next cycle: natural order again
    }
}
