import Foundation
import SalemCore
import SalemLibrary
import Testing

@testable import SalemPlayback

/// The controller against a fake engine and an in-memory database: `finishTrack()` stands in for the end of the
/// current track, and a second controller on the same database for a relaunch.
@MainActor
struct PlaybackControllerTests {
    let database: LibraryDatabase
    let engine = FakeEngine()
    let controller: PlaybackController
    let tracks = ["a", "b", "c", "d"]
    let album = PlaylistSource.folder(sourceID: 1, path: "Album")

    init() throws {
        database = try .inMemory()
        controller = Self.controller(engine, database)
    }

    static func controller(_ engine: FakeEngine, _ database: LibraryDatabase) -> PlaybackController {
        PlaybackController(
            engine: engine, database: database, trackURL: { URL(filePath: "/\($0).m4a") }, rng: SplitMix64(seed: 7))
    }

    @Test func playingFromATrackLoadsItAndQueuesTheNextOne() {
        controller.play(tracks, in: album, startingAt: "b")
        #expect(engine.playing == "b" && engine.queued == "c")
        #expect(controller.isPlaying && controller.queue?.current == "b")
    }

    @Test func eachEndMovesTheQueueToWhatTheEngineQueued() {
        controller.play(tracks, in: album)
        engine.finishTrack()
        #expect(controller.queue?.current == "b" && engine.queued == "c")
    }

    @Test func theEndOfTheQueueWithRepeatOffStopsAtTheTop() {
        controller.play(tracks, in: album, startingAt: "d")
        #expect(engine.queued == nil)
        engine.finishTrack()
        #expect(engine.playing == "a" && !controller.isPlaying && controller.queue?.current == "a")
    }

    /// The invariant behind `upcoming`: with shuffle + repeat all, every cycle end reshuffles, and the engine must still
    /// play exactly what the queue says.
    @Test func withShuffleAndRepeatAllTheEngineAndTheQueueNeverDisagree() {
        controller.play(tracks, in: album)
        controller.setShuffle(true)
        controller.setRepeat(.all)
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

    /// Least played first (Phase 10): each new cycle is drawn with the play counts, so the one track played far less
    /// starts almost every cycle (~94%; 25% evenly).
    @Test func leastPlayedFirstDrawsEachCycleWithThePlays() throws {
        try insertTracks()
        for id in ["b", "c", "d"] { for _ in 0..<50 { try database.recordPlay(of: id, at: .now) } }
        controller.defaultRules = { PlaybackRules(shuffle: true, repeatMode: .all, leastPlayedFirst: true) }
        controller.play(tracks, in: album)
        var firsts: [String] = []
        for _ in 0..<20 {
            firsts.append(controller.queue?.current ?? "")
            for _ in tracks { engine.finishTrack() }
        }
        #expect(firsts.count { $0 == "a" } >= 15)
    }

    @Test func repeatOneRepeatsAtTheEndButNotOnASkip() {
        controller.play(tracks, in: album)
        controller.setRepeat(.one)
        #expect(engine.queued == "a")
        engine.finishTrack()
        #expect(engine.playing == "a" && engine.queued == "a")
        controller.next()
        #expect(engine.playing == "b" && engine.queued == "b" && controller.rules.repeatMode == .one)
    }

    /// A play counts once per listen: at the end, or past half when skipped; never before half.
    @Test func aTrackCountsAPlayAtItsEndOrPastHalf() throws {
        try database.writer.write { db in
            for id in tracks {
                try Blob(id: id, size: 1, fileExtension: "m4a").insert(db)
                try Track(blobID: id, duration: 100).insert(db)
            }
        }
        controller.play(tracks, in: album)
        engine.finishTrack()  // "a" played to its end
        engine.seek(to: 49)
        controller.next()  // "b" skipped before half
        engine.seek(to: 50)
        controller.next()  // "c" skipped at half
        controller.setRepeat(.one)
        engine.finishTrack()
        engine.finishTrack()  // "d" twice with repeat one
        #expect(try tracks.map(database.plays) == [1, 0, 1, 2])
    }

    /// Restarting a track (previous after 3 seconds) begins a new listen; the end of the queue counts once.
    @Test func aRestartIsANewListenAndTheLastTrackCountsOnce() throws {
        try insertTracks()
        controller.play(tracks, in: album, startingAt: "d")
        engine.seek(to: 60)
        controller.previous()  // counted at 60 of 100, then a new listen from 0
        engine.seek(to: 50)
        engine.finishTrack()  // the end, with repeat off: stops at the top
        #expect(try database.plays(of: "d") == 2)
        #expect(try database.plays(of: "a") == 0)
    }

    /// A restored queue isn't a listen until it plays: skipping it past half counts nothing.
    @Test func aRestoredTrackDoesntCountUntilItPlays() throws {
        try insertTracks()
        controller.play(tracks, in: album)
        engine.seek(to: 80)
        controller.pause()
        controller.save()
        let engine = FakeEngine()
        let relaunched = Self.controller(engine, database)
        relaunched.restore()
        relaunched.next()
        // Left at 80 of 100 without leaving the track or a 5-second check: nothing counted before the relaunch, and a
        // skip of the restored track, never played, adds nothing.
        #expect(try database.plays(of: "a") == 0)
    }

    private func insertTracks(tags: [String: [String]] = [:]) throws {
        try database.writer.write { db in
            for id in tracks {
                try Blob(id: id, size: 1, fileExtension: "m4a").insert(db)
                try Track(blobID: id, duration: 100, tags: tags).insert(db)
            }
        }
    }

    /// ReplayGain (D12): the album's gain in order, the track's own once shuffled, from the next track on.
    @Test func playsAtTheAlbumGainInOrderAndTheTrackGainShuffled() throws {
        try insertTracks(tags: ["REPLAYGAIN_TRACK_GAIN": ["-20 dB"], "REPLAYGAIN_ALBUM_GAIN": ["-6.0206 dB"]])
        controller.play(tracks, in: album)
        #expect(abs(engine.volume - 0.5) < 0.0001 && abs(engine.queuedVolume - 0.5) < 0.0001)
        controller.setShuffle(true)
        #expect(abs(engine.volume - 0.5) < 0.0001 && abs(engine.queuedVolume - 0.1) < 0.0001)
        engine.finishTrack()
        #expect(abs(engine.volume - 0.1) < 0.0001)
    }

    /// Turning the setting off restores full volume at once, to the track playing and the queued one.
    @Test func turningReplayGainOffAppliesAtOnce() throws {
        try insertTracks(tags: ["REPLAYGAIN_TRACK_GAIN": ["-20 dB"]])
        controller.play(tracks, in: album)
        #expect(abs(engine.volume - 0.1) < 0.0001)
        controller.usesReplayGain = { false }
        controller.replayGainChanged()
        #expect(engine.volume == 1 && engine.queuedVolume == 1 && engine.playing == "a")
    }

    /// The first track of another playlist, or of a relaunch, follows that playlist's shuffle, not the one left.
    @Test func theFirstTrackOfAPlaylistUsesItsOwnMode() throws {
        try insertTracks(tags: ["REPLAYGAIN_TRACK_GAIN": ["-20 dB"], "REPLAYGAIN_ALBUM_GAIN": ["-6.0206 dB"]])
        controller.defaultRules = { PlaybackRules(shuffle: true) }
        controller.play(tracks, in: album)
        #expect(abs(engine.volume - 0.1) < 0.0001 && abs(engine.queuedVolume - 0.1) < 0.0001)
        controller.pause()
        let engine = FakeEngine()
        Self.controller(engine, database).restore()
        #expect(abs(engine.volume - 0.1) < 0.0001)
    }

    @Test func aTrackWithoutReplayGainPlaysAtFullVolume() throws {
        try insertTracks()
        controller.play(tracks, in: album)
        #expect(engine.volume == 1 && engine.queuedVolume == 1)
    }

    /// A file that can't be played is skipped, and isn't a listen (plan D17).
    @Test func aTrackThatFailsMovesOnWithoutCountingAPlay() throws {
        try insertTracks()
        controller.play(tracks, in: album, startingAt: "c")
        engine.failTrack()
        #expect(engine.playing == "d" && controller.queue?.current == "d")
        engine.failTrack()  // the last one: stops at the top, as at the end of the queue
        #expect(engine.playing == "a" && !controller.isPlaying)
        #expect(try database.plays(of: "c") == 0 && database.plays(of: "d") == 0)
    }

    @Test func aSkipOnTheLastTrackWithRepeatOffStops() {
        controller.play(tracks, in: album, startingAt: "d")
        controller.next()
        #expect(engine.playing == "a" && !controller.isPlaying)
    }

    @Test func previousRestartsAfterThreeSecondsAndGoesBackBefore() {
        controller.play(tracks, in: album, startingAt: "c")
        engine.elapsed = 10
        controller.previous()
        #expect(engine.playing == "c" && engine.elapsed == 0)
        engine.elapsed = 1
        controller.previous()
        #expect(engine.playing == "b" && engine.queued == "c")
    }

    @Test func previousOnTheFirstTrackRestartsItOrLoopsBackWithRepeat() {
        controller.play(tracks, in: album)
        engine.elapsed = 1
        controller.previous()
        #expect(engine.playing == "a" && engine.elapsed == 0)
        controller.setRepeat(.all)
        controller.previous()
        #expect(engine.playing == "d" && controller.queue?.current == "d" && engine.queued == "a")
    }

    @Test func turningShuffleOnKeepsTheTrackAndRequeues() {
        controller.play(tracks, in: album)
        engine.elapsed = 42
        controller.setShuffle(true)
        #expect(engine.playing == "a" && engine.elapsed == 42 && engine.loads == 1)
        #expect(engine.queued == controller.queue.map { $0.trackIDs[$0.order[1]] })
    }

    @Test func aPauseFromTheSystemReachesTheController() {
        controller.play(tracks, in: album)
        engine.pause()  // e.g. a phone call
        #expect(!controller.isPlaying)
    }
}

extension PlaybackControllerTests {
    @Test func aRelaunchRestoresTheTrackAndSecondPaused() throws {
        controller.play(tracks, in: album, startingAt: "c")
        engine.elapsed = 83.5
        controller.save()  // what going to the background does

        let relaunched = FakeEngine()
        Self.controller(relaunched, database).restore()
        #expect(relaunched.playing == "c" && relaunched.elapsed == 83.5 && !relaunched.isPlaying)
        #expect(relaunched.queued == "d")
    }

    /// A pause may be the last moment before iOS ends the app (a car switched off): its second is saved at once.
    @Test func aPauseSavesTheSecond() throws {
        controller.play(tracks, in: album, startingAt: "c")
        engine.elapsed = 61
        engine.pause()  // from anywhere: the app, the system, a route change
        #expect(try database.lastPlayed()?.queue.elapsed == 61)
    }

    @Test func aSaveBeforeTheEngineReachedTheRestoredSecondKeepsIt() throws {
        controller.play(tracks, in: album, startingAt: "c")
        engine.elapsed = 83.5
        controller.save()

        let relaunched = FakeEngine()
        let restored = Self.controller(relaunched, database)
        restored.restore()
        relaunched.elapsed = 0  // AVPlayer before the item is ready
        restored.save()
        #expect(try database.lastPlayed()?.queue.elapsed == 83.5)
    }

    @Test func comingBackToAPlaylistResumesWhereItWasLeft() {
        controller.play(tracks, in: album, startingAt: "c")
        engine.elapsed = 30
        controller.play(["x", "y"], in: .folder(sourceID: 1, path: "Other"))
        #expect(engine.playing == "x")
        controller.play(tracks, in: album)
        #expect(engine.playing == "c" && engine.elapsed == 30)
    }

    @Test func withNewCycleComingBackStartsOver() throws {
        controller.play(tracks, in: album, startingAt: "c")
        var playlist = try #require(controller.playlist)
        playlist.rules.onReturn = .newCycle  // the per-playlist settings screen (Phase 3)
        try database.update(playlist)
        controller.play(["x"], in: .folder(sourceID: 1, path: "Other"))
        controller.play(tracks, in: album)
        #expect(engine.playing == "a" && engine.elapsed == 0)
    }

    /// The Shuffle button: shuffle on, then a new cycle, even on the playlist playing with `onReturn` resume.
    @Test func aNewCycleStartsOverReshuffledWithoutTheLastTrackFirst() {
        controller.play(tracks, in: album, startingAt: "c")
        engine.elapsed = 30
        controller.setShuffle(true)
        controller.play(tracks, in: album, newCycle: true)
        #expect(engine.playing != "c" && engine.elapsed == 0 && controller.queue?.position == 0)
        #expect(controller.rules.onReturn == .resume)  // the saved rule is untouched
    }

    @Test func aTapOnAShuffledPlaylistThatHasntStartedSkipsNothing() throws {
        _ = try database.playlist(for: album, rules: PlaybackRules(shuffle: true))
        controller.play(tracks, in: album, startingAt: "c")
        var played: [String?] = []
        repeat {
            played.append(engine.playing)
            engine.finishTrack()
        } while controller.isPlaying
        #expect(played.first == "c" && played.compactMap { $0 }.sorted() == tracks)
    }

    @Test func aTrackPlayedForAWhileCountsAsPlayedWhenJumpingAway() throws {
        _ = try database.playlist(for: album, rules: PlaybackRules(shuffle: true))
        controller.play(tracks, in: album)
        let other = try #require(tracks.first { $0 != engine.playing })
        engine.elapsed = 30  // the queue itself still says 0: only the engine knows
        controller.jump(to: other)
        #expect(controller.queue?.position == 1)  // the first track stays behind it, as played
    }

    @Test func aRescanRequeuesWithoutInterruptingTheTrack() {
        controller.play(tracks, in: album)
        let loads = engine.loads
        controller.reconcile(with: ["a", "c", "d"])  // "b", queued next, is gone
        #expect(engine.playing == "a" && engine.queued == "c" && engine.loads == loads)
    }

    @Test func aRescanThatRemovedTheCurrentTrackMovesOn() {
        controller.play(tracks, in: album, startingAt: "b")
        controller.reconcile(with: ["a", "c", "d"])
        #expect(engine.playing == "c" && controller.isPlaying && controller.queue?.current == "c")
    }

    /// A file that changed on its server (a retag, plan D8): the sync renamed its track in the saved queue, and the
    /// track playing goes on under its new ID rather than being skipped.
    @Test func aRescanThatChangedTheCurrentFileKeepsPlaying() throws {
        controller.play(tracks, in: album, startingAt: "b")
        let loads = engine.loads
        let playlistID = try #require(controller.playlist?.id)
        let queue = try #require(controller.queue)
        try database.save(queue.renaming("b", to: "B"), of: playlistID, at: .now)  // as `LibraryDatabase.carry` does
        controller.reconcile(with: ["a", "B", "c", "d"])
        #expect(controller.queue?.current == "B" && controller.renamed["b"] == "B")
        #expect(engine.playing == "b" && engine.loads == loads)
    }

    /// A saved queue in another order (another device's) pairs a removed track with one already queued: no rename.
    @Test func aRemovedTrackIsntRenamedToOneAlreadyQueued() throws {
        controller.play(tracks, in: album, startingAt: "a")
        let playlistID = try #require(controller.playlist?.id)
        let reordered = QueueState(trackIDs: ["a", "c", "b", "d"], order: [0, 1, 2, 3], position: 0, elapsed: 0)
        try database.save(reordered, of: playlistID, at: .now)
        controller.reconcile(with: ["a", "c", "d"])  // "b" is gone
        #expect(controller.renamed["b"] == nil && controller.queue?.trackIDs.contains("b") == false)
    }

    @Test func aNewPlaylistStartsFromTheAppDefaults() throws {
        controller.defaultRules = { PlaybackRules(repeatMode: .all) }
        controller.play(tracks, in: album, startingAt: "d")
        #expect(engine.queued == "a")  // repeat all wraps around
        controller.defaultRules = { PlaybackRules() }  // existing playlists keep theirs
        controller.play(["x"], in: .folder(sourceID: 1, path: "Other"))
        #expect(try database.playlist(for: album).rules.repeatMode == .all)
    }

    @Test func rulesSetBeforeAPlaylistIsPlayedApplyWhenItIs() {
        controller.setRules(PlaybackRules(repeatMode: .one), of: album)
        #expect(controller.playlist == nil)  // nothing starts playing
        controller.play(tracks, in: album)
        #expect(engine.queued == "a")
    }

    @Test func rulesSetOnThePlayingPlaylistApplyAtOnce() {
        controller.play(tracks, in: album, startingAt: "b")
        controller.setRules(PlaybackRules(shuffle: true, repeatMode: .one), of: album)
        #expect(controller.rules.shuffle && engine.queued == "b" && engine.playing == "b")
        #expect(controller.queue?.current == "b" && controller.queue?.order.count == tracks.count)
    }

    /// Every way the track changes is saved, not only playing a playlist: a relaunch resumes the track you were on.
    @Test func skipsJumpsAndRescansAreSaved() throws {
        controller.play(tracks, in: album)
        controller.next()
        #expect(try database.lastPlayed()?.queue.current == "b")
        controller.jump(to: "d")
        #expect(try database.lastPlayed()?.queue.current == "d")
        controller.previous()
        #expect(try database.lastPlayed()?.queue.current == "c")
        controller.reconcile(with: ["a", "b", "d"])  // "c" is gone
        #expect(try database.lastPlayed()?.queue.current == "d")
    }

    @Test func rulesArePerPlaylistAndSaved() throws {
        controller.play(tracks, in: album)
        controller.setShuffle(true)
        controller.play(["x"], in: .folder(sourceID: 1, path: "Other"))
        #expect(!controller.rules.shuffle)
        #expect(try database.playlist(for: album).rules.shuffle)
    }
}

extension PlaybackControllerTests {
    @Test func deletingThePlayingPlaylistStopsAndForgetsIt() {
        controller.play(tracks, in: album)
        controller.forget(.folder(sourceID: 1, path: "Other"))  // not the one playing: nothing changes
        #expect(controller.queue?.current == "a" && engine.isPlaying)

        controller.forget(album)
        #expect(controller.playlist == nil && controller.queue == nil)
        #expect(!engine.isPlaying && engine.queued == nil)
        controller.togglePlayPause()  // from the lock screen: nothing to play
        #expect(!engine.isPlaying)
    }

    /// Up Next (plan D21): the engine queues what the edited queue says, the track playing goes on, and it's saved.
    @Test func upNextEditsRequeueWithoutInterrupting() throws {
        controller.play(tracks, in: album)
        let loads = engine.loads
        controller.playNext("d")
        #expect(engine.queued == "d" && controller.queue?.upNext == ["d", "b", "c"])
        controller.removeUpNext([0])
        #expect(engine.queued == "b")
        controller.moveUpNext([1], to: 0)
        #expect(engine.queued == "c" && engine.playing == "a" && engine.loads == loads)
        let id = try #require(controller.playlist?.id)
        #expect(try database.savedQueue(of: id)?.upNext == ["c", "b"])
        engine.finishTrack()
        #expect(controller.queue?.current == "c")
    }

    /// A command right as a track ends, before the engine reported it: the advance is handled first, so the queue
    /// follows the track playing and the command applies to it (an Up Next edit, a skip from CarPlay).
    @Test func aCommandAsATrackEndsHandlesTheAdvanceFirst() {
        controller.play(tracks, in: album)
        engine.finishTrackUnheard()  // "b" plays
        controller.playNext("d")
        #expect(controller.queue?.current == "b" && engine.playing == "b" && engine.queued == "d")

        engine.finishTrackUnheard()  // "d" plays
        controller.next()
        #expect(controller.queue?.current == "c" && engine.playing == "c")
    }

    /// Another playlist played as a track ends: the one left is saved on the track that was playing.
    @Test func playingAnotherPlaylistAsATrackEndsSavesTheTrackPlaying() throws {
        controller.play(tracks, in: album)
        engine.finishTrackUnheard()  // "b" plays
        controller.play(["x", "y"], in: .folder(sourceID: 1, path: "Other"))
        #expect(controller.queue?.current == "x" && engine.playing == "x" && engine.queued == "y")
        let id = try #require(try database.savedPlaylist(for: album)?.id)
        #expect(try database.savedQueue(of: id)?.current == "b")
    }

    // MARK: Playing on demand (plan D25)

    /// A track only on its server downloads, then plays; the next one downloads ahead, and the engine queues it once
    /// it's here.
    @Test func aTrackOnItsServerDownloadsThenPlays() async throws {
        let (engine, controller, fetcher) = try onDemand()
        controller.play(["a", "~b", "~c", "d"], in: album, startingAt: "~b")
        #expect(controller.fetching == "~b" && controller.queue?.current == "~b" && engine.playing == nil)
        try await until { Set(fetcher.asked) == ["~b", "~c"] }  // "d" is here

        fetcher.finish("~b")
        try await until { engine.playing == "B" }
        #expect(controller.fetching == nil && controller.queue?.current == "B" && controller.isPlaying)
        #expect(controller.renamed == ["~b": "B"])  // views loaded before know it as "~b"
        #expect(engine.queued == nil)  // "~c" is still downloading
        fetcher.finish("~c")
        try await until { engine.queued == "C" }
        engine.finishTrack()
        #expect(controller.queue?.current == "C")
    }

    /// A download that fails leaves the track paused, says why, and nothing plays in its place.
    @Test func aDownloadThatFailsSaysWhy() async throws {
        let (engine, controller, fetcher) = try onDemand()
        controller.play(["a", "~b"], in: album)
        controller.play(["a", "~b"], in: album, startingAt: "~b")
        #expect(engine.playing == "a" && !engine.isPlaying)  // paused, not playing the track left
        try await until { fetcher.asked.contains("~b") }
        fetcher.finish("~b", failing: URLError(.timedOut))
        try await until { controller.notice != nil }
        #expect(controller.fetching == nil && controller.queue?.current == "~b" && !engine.isPlaying)
    }

    /// The next track not here yet: the engine has nothing queued, so at the end of the current one it downloads.
    @Test func atTheEndTheNextTrackDownloadsIfItIsntHere() async throws {
        let (engine, controller, fetcher) = try onDemand()
        controller.play(["a", "~b"], in: album)
        #expect(engine.queued == nil)
        engine.finishTrack()
        #expect(controller.queue?.current == "~b" && controller.fetching == "~b")
        try await until { fetcher.asked.filter { $0 == "~b" }.count == 2 }  // ahead, then to play
        fetcher.finish("~b")
        try await until { engine.playing == "B" && engine.isPlaying }
    }

    /// Left while its current track downloaded, then relaunched offline: it comes back paused on that track.
    @Test func aTrackNotDownloadedIsRestoredEvenOutOfReach() async throws {
        let (_, controller, _) = try onDemand()
        controller.play(["~b", "a"], in: album)
        #expect(controller.fetching == "~b")
        let (engine, relaunched, fetcher) = try onDemand(inserting: false)
        relaunched.downloadBlocked = { _ in CocoaError(.userCancelled) }
        relaunched.restore()
        #expect(relaunched.queue?.current == "~b" && relaunched.notice == nil && engine.playing == nil)
        #expect(relaunched.playlist != nil && fetcher.asked.isEmpty)
    }

    /// A sync that downloaded a track of the queue renamed it in the saved one: the queue here follows, the music goes
    /// on, and the engine queues it.
    @Test func aTrackDownloadedBySyncKeepsItsPlaceInTheQueue() async throws {
        let (engine, controller, _) = try onDemand()
        try await database.writer.write { db in
            var source = Source(kind: .webdav, name: "Server")
            try source.insert(db)
            try Blob(id: "B", size: 1, fileExtension: "m4a").insert(db)
            try SyncEntry(sourceID: source.id!, path: "b.flac", size: 1, modified: .now, blobID: "B").insert(db)
        }
        controller.play(["a", "~1/b.flac"], in: album)
        // Renamed as it comes up, while the sync still runs, not only once it ends (`reconcile`).
        #expect(controller.queue?.trackIDs == ["a", "B"] && engine.playing == "a" && engine.queued == "B")
        controller.reconcile(with: ["a", "B"])
        #expect(controller.queue?.trackIDs == ["a", "B"] && engine.playing == "a" && engine.queued == "B")
        controller.play(["a", "B"], in: album, startingAt: "~1/b.flac")  // from a row loaded before
        #expect(engine.playing == "B")
    }

    /// Out of reach (offline, say): a track not on this device is skipped, going on and going back; asked for by
    /// itself, it says why and nothing changes. Back in reach, it's next again.
    @Test func tracksOutOfReachAreSkipped() async throws {
        let (engine, controller, fetcher) = try onDemand()
        controller.downloadBlocked = { _ in CocoaError(.userCancelled) }
        controller.play(["a", "~b", "d"], in: album)
        #expect(engine.playing == "a" && engine.queued == "d")
        controller.play(["a", "~b", "d"], in: album, startingAt: "~b")
        #expect(controller.notice?.kind == .notDownloaded && controller.notice?.track == nil)  // no tags: untitled
        #expect(controller.notice?.error is CocoaError && controller.queue?.current == "a")
        controller.next()
        controller.previous()
        #expect(engine.playing == "a")

        controller.downloadBlocked = { _ in nil }
        controller.availabilityChanged()
        #expect(engine.queued == nil)  // "~b" is next again, downloading ahead
        try await until { fetcher.asked == ["~b"] }
    }

    @Test func nothingInReachSaysSo() throws {
        let (engine, controller, _) = try onDemand()
        controller.downloadBlocked = { _ in CocoaError(.userCancelled) }
        controller.play(["~b", "~c"], in: album)
        #expect(controller.notice?.kind == .nothingDownloaded && engine.playing == nil)
    }

    /// Skipping a long stretch of tracks out of reach works forward and backward using the in-memory snapshot.
    @Test func skipsManyOutOfReachTracksForwardAndBackward() throws {
        let missing = (0..<250).map { "~m\($0)" }
        try database.writer.write { db in
            for id in missing { try Blob(id: id, size: 1, fileExtension: "flac", stored: false).insert(db) }
        }
        let (engine, controller, _) = try onDemand(inserting: false)
        controller.downloadBlocked = { _ in CocoaError(.userCancelled) }
        controller.play(["a"] + missing + ["d"], in: album)
        #expect(engine.playing == "a" && engine.queued == "d")

        controller.next()
        #expect(engine.playing == "d")

        engine.elapsed = 1
        controller.previous()
        #expect(engine.playing == "a")
    }

    /// A controller whose tracks "~b" and "~c" are only on their server, downloaded through the fetcher; inserted
    /// unless `inserting` is false (a second controller on the same database).
    private func onDemand(inserting: Bool = true) throws -> (FakeEngine, PlaybackController, Fetcher) {
        if inserting {
            try database.writer.write { db in
                for id in ["~b", "~c"] { try Blob(id: id, size: 1, fileExtension: "flac", stored: false).insert(db) }
            }
        }
        let engine = FakeEngine()
        let fetcher = Fetcher()
        let controller = PlaybackController(
            engine: engine, database: database,
            trackURL: { Blob.isProvisional($0) ? nil : URL(filePath: "/\($0).m4a") }, rng: SplitMix64(seed: 7))
        controller.fetch = { try await fetcher.fetch($0) }
        return (engine, controller, fetcher)
    }

    /// Waits for `condition`, up to a second.
    private func until(_ condition: () -> Bool) async throws {
        for _ in 0..<100 where !condition() { try await Task.sleep(for: .milliseconds(10)) }
        try #require(condition())
    }
}

/// Another device's queue (plan D31): taken when nothing plays here, or what plays is what was restored, briefly.
extension PlaybackControllerTests {
    var theMacsQueue: QueueState { QueueState(trackIDs: tracks, order: [0, 1, 2, 3], position: 2, elapsed: 42) }

    @Test func anotherDevicesQueueIsTakenPausedWhenNothingPlays() throws {
        controller.play(tracks, in: album, startingAt: "a")
        engine.pause()
        controller.take(theMacsQueue, of: album, playedAt: .now, trackIDs: tracks)
        #expect(engine.playing == "c" && engine.elapsed == 42 && !engine.isPlaying)
        #expect(try database.lastPlayed()?.queue.current == "c")
    }

    @Test func whatPlaysHereIsntReplaced() {
        controller.play(tracks, in: album, startingAt: "a")
        controller.take(theMacsQueue, of: album, playedAt: .now, trackIDs: tracks)
        #expect(engine.playing == "a")
    }

    /// A car plays what was restored as it connects, before the sync is back: the other device's queue still takes
    /// over, playing on; not after 20 seconds of it.
    @Test(arguments: zip([15.0, 25], [true, false]))
    func aRestoredTrackPlayingBrieflyGivesWay(played: TimeInterval, taken: Bool) throws {
        controller.play(tracks, in: album, startingAt: "a")
        engine.elapsed = 10
        engine.pause()

        let car = FakeEngine()
        let restored = Self.controller(car, database)
        restored.restore()
        restored.play()
        car.elapsed = 10 + played
        restored.take(theMacsQueue, of: album, playedAt: .now, trackIDs: tracks)
        #expect((car.playing == "c") == taken && car.isPlaying)
    }

    /// A restored track sought (Previous restarts it) is the user's: another device's queue no longer takes over.
    @Test func aRestoredTrackSoughtStays() throws {
        controller.play(tracks, in: album, startingAt: "a")
        engine.elapsed = 10
        engine.pause()

        let car = FakeEngine()
        let restored = Self.controller(car, database)
        restored.restore()
        restored.play()
        restored.seek(to: 0)
        car.elapsed = 5
        restored.take(theMacsQueue, of: album, playedAt: .now, trackIDs: tracks)
        #expect(car.playing == "a")
    }
}

/// Downloads that end when the test says: a track "~x" is stored as "X".
@MainActor
final class Fetcher {
    private(set) var asked: [TrackID] = []
    private var waiting: [TrackID: [CheckedContinuation<TrackID, any Error>]] = [:]

    func fetch(_ id: TrackID) async throws -> TrackID {
        asked.append(id)
        return try await withCheckedThrowingContinuation { waiting[id, default: []].append($0) }
    }

    func finish(_ id: TrackID, failing error: (any Error)? = nil) {
        for continuation in waiting.removeValue(forKey: id) ?? [] {
            if let error {
                continuation.resume(throwing: error)
            } else {
                continuation.resume(returning: id.dropFirst().uppercased())
            }
        }
    }
}

/// Plays nothing: it records what it was told and reports as AVQueuePlayerEngine would.
@MainActor
final class FakeEngine: PlaybackEngine {
    var onEvent: ((PlaybackEvent) -> Void)?
    var upcoming: (() -> (url: URL, volume: Float)?)?
    var isPlaying = false
    var elapsed: TimeInterval = 0
    /// Tracks by ID (the URL's file name without extension).
    private(set) var playing: String?
    private(set) var queued: String?
    private(set) var volume: Float = 1
    private(set) var queuedVolume: Float = 1
    private(set) var loads = 0
    /// An advance not reported yet (`finishTrackUnheard`).
    private var unheard = false

    func load(_ url: URL, volume: Float, at time: TimeInterval) {
        playing = id(url)
        self.volume = volume
        elapsed = time
        loads += 1
        refreshUpcoming()
    }

    func refreshUpcoming() {
        if unheard { return settle() }  // as AVQueuePlayerEngine: a pending advance queues afresh
        queueUpcoming()
    }

    func settle() {
        guard unheard else { return }
        unheard = false
        onEvent?(.advanced)
        queueUpcoming()
    }

    private func queueUpcoming() {
        let next = upcoming?()
        queued = next.map { id($0.url) }
        queuedVolume = next?.volume ?? 1
    }

    func setVolume(_ volume: Float) { self.volume = volume }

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
        onEvent?(.timeJumped)
    }

    func finishTrack() {
        elapsed = 0
        playing = queued
        volume = queuedVolume
        if queued != nil {
            onEvent?(.advanced)
            refreshUpcoming()
        } else {
            onEvent?(.ended)
        }
    }

    /// The current track ends and the queued one plays, but the engine hasn't reported it yet, as when its
    /// callback is still waiting for the main actor.
    func finishTrackUnheard() {
        elapsed = 0
        playing = queued
        volume = queuedVolume
        queued = nil
        unheard = true
    }

    /// The current track can't be played: the engine moves on as at its end.
    func failTrack() {
        onEvent?(.failed)
        finishTrack()
    }

    private func id(_ url: URL) -> String {
        url.deletingPathExtension().lastPathComponent
    }
}
