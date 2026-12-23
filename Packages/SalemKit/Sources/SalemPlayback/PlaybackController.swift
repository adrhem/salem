import Foundation
import OSLog
import Observation
import SalemCore
import SalemLibrary

/// Plays one playlist's queue (`QueueState`, plan D10) through a `PlaybackEngine`. The UI and the system controls go
/// through it.
///
/// Each playlist keeps its own queue in the database: saved on every track change, every 5 seconds while playing, on
/// every pause and whenever the app calls `save()` (going to the background, an interruption). Coming back to a playlist follows its
/// `onReturn` rule, and `restore()` brings back the last one played, paused at the same second.
///
/// It keeps the state after the current track (`upcoming`), computed once, so the track the engine queued is exactly
/// the one the queue moves to: at the end of a shuffled cycle, computing it twice would shuffle twice.
@MainActor @Observable
public final class PlaybackController {
    /// The playlist being played; nil until something is played or restored.
    public private(set) var playlist: Playlist?
    /// Nil until something is played.
    public private(set) var queue: QueueState?
    public private(set) var isPlaying = false
    /// The current track while it downloads to play (plan D25): it isn't on this device yet. Views show it loading.
    public private(set) var fetching: TrackID?
    /// Why the last track asked for couldn't play (plan D25): its download failed, or it's out of reach. The app shows
    /// it for a moment.
    public private(set) var notice: Notice?

    /// The tracks renamed this session as they were downloaded (plan D25) or their files changed (plan D8), old ID to new: views loaded before a rename
    /// still know a track by its old ID, until they reload.
    @ObservationIgnored public private(set) var renamed: [TrackID: TrackID] = [:]

    /// The track playing and the next two (plan D25): the cache must keep them, as the engine may have them loaded.
    public var playingSoon: Set<TrackID> {
        Set([queue?.current, upcoming?.current, upcoming?.upNext.first].compactMap { $0 })
    }

    /// Something the user should know about playback, as values the app words (plan D28).
    public struct Notice: Identifiable, Equatable, Sendable {
        public enum Kind: Sendable {
            /// No track left in the playlist can be played or downloaded now.
            case nothingDownloaded
            /// `track` isn't on this device and can't be downloaded now: skipped.
            case notDownloaded
            /// `track`'s download failed.
            case couldNotPlay
        }

        /// Each notice its own, so the same one twice shows twice.
        public let id = UUID()
        public let kind: Kind
        /// The track's title; nil for none, or an untitled track.
        public let track: String?
        /// Why: `downloadBlocked`'s error, or the download's.
        public let error: (any Error)?

        public static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    }

    /// Called after anything the system's Now Playing shows changed: the track, playing or paused, a seek, shuffle or
    /// repeat.
    @ObservationIgnored public var onChange: (() -> Void)?
    /// The rules a playlist starts with, read when it's first played: the app's defaults (plan D15). Changing them
    /// later leaves existing playlists as they are.
    @ObservationIgnored public var defaultRules: () -> PlaybackRules = { PlaybackRules() }
    /// Whether tracks play at their ReplayGain (D12), the app's setting; call `replayGainChanged()` when it changes.
    @ObservationIgnored public var usesReplayGain: () -> Bool = { true }
    /// Downloads a track not on this device and returns its ID once stored, its SHA-256 (plan D25); nil when nothing
    /// can be downloaded (the synthetic library).
    @ObservationIgnored public var fetch: ((TrackID) async throws -> TrackID)?
    /// Why a track not on this device can't be downloaded now (no connection, Wi-Fi only, its server out of reach);
    /// nil when it can. Such a track is skipped; call `availabilityChanged()` when this changes.
    @ObservationIgnored public var downloadBlocked: (TrackID) -> (any Error)? = { _ in nil }

    @ObservationIgnored private var upcoming: QueueState?
    /// False from a load until the engine played or jumped: until then its `elapsed` may not be the loaded second yet,
    /// and saving it would overwrite the saved one with 0.
    @ObservationIgnored private var positionIsLive = false
    /// Whether this listen of the current track was counted (`countPlay`); false again on every track change.
    @ObservationIgnored private var playCounted = false
    /// The current track's length, for the halfway mark; 0 when unknown, and then only its end counts.
    @ObservationIgnored private var currentDuration: TimeInterval = 0
    /// Whether the engine holds the current track. Not while it downloads (plan D25): the engine still holds the one
    /// left, paused, which must not play in its place.
    @ObservationIgnored private var holdsCurrent = false
    /// Tracks downloading ahead of the current one.
    @ObservationIgnored private var fetchingAhead: Set<TrackID> = []
    /// The track `restore()` loaded and its second then: until it plays 20 seconds, another device's queue may still
    /// take its place (`take`), and it doesn't count as played here.
    @ObservationIgnored private var restored: (track: TrackID, elapsed: TimeInterval)?
    @ObservationIgnored private let engine: any PlaybackEngine
    @ObservationIgnored private let database: LibraryDatabase
    @ObservationIgnored private let trackURL: (TrackID) -> URL?
    @ObservationIgnored private var rng: any RandomNumberGenerator
    @ObservationIgnored private let log = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "Salem", category: "playback")

    /// `trackURL` finds a track's file; nil if it's gone from the library.
    public init(
        engine: any PlaybackEngine, database: LibraryDatabase, trackURL: @escaping (TrackID) -> URL?,
        rng: any RandomNumberGenerator = SystemRandomNumberGenerator()
    ) {
        self.engine = engine
        self.database = database
        self.trackURL = trackURL
        self.rng = rng
        engine.upcoming = { [unowned self] in upcoming?.current.flatMap { playable($0, rules: rules) } }
        engine.onEvent = { [unowned self] in handle($0) }
        Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard let self else { return }  // strong only until the next sleep, so the controller can go away
                if isPlaying {
                    countPlay()
                    save()
                }
            }
        }
    }

    public var rules: PlaybackRules { playlist?.rules ?? PlaybackRules() }

    /// Seconds into the current track. Not observed: a view that shows it refreshes on a timer.
    public var elapsed: TimeInterval { holdsCurrent ? engine.elapsed : queue?.elapsed ?? 0 }

    /// Plays the playlist of `source`, whose tracks are now `trackIDs` (natural order): from `track` if given, else
    /// where its `onReturn` rule says (where it was left, by default; from the top the first time). `newCycle` starts
    /// a new cycle whatever `onReturn` says, as the Shuffle button does: reshuffled with shuffle on, never starting with
    /// the last track played.
    public func play(
        _ trackIDs: [TrackID], in source: PlaylistSource, startingAt track: TrackID? = nil, newCycle: Bool = false
    ) {
        let track = track.map(latest)  // from a view loaded before a sync downloaded it
        if let track, isOutOfReach(track) { return sayOutOfReach(track) }
        engine.settle()  // a track that just ended moves the queue being left on first, so it's saved where it plays
        save()
        guard let playlist = attempt({ try database.playlist(for: source, rules: defaultRules()) }),
            let id = playlist.id
        else { return }
        var rules = playlist.rules
        if newCycle { rules.onReturn = .newCycle }  // only for `reenter` below: the saved rule doesn't change
        var state: QueueState
        if id == self.playlist?.id, let queue = liveQueue() {
            guard track != nil || newCycle else { return play() }  // already the current playlist
            state = queue.reconcile(with: trackIDs, rules: rules, using: &rng)
            if newCycle { state = state.reenter(rules: rules, plays: plays(for: rules), using: &rng) }
        } else if let saved = attempt({ try database.savedQueue(of: id) }) ?? nil {
            // The folder may have changed since: reconcile first (D10).
            // Resumed, the plays aren't needed: not read.
            state = saved.reconcile(with: trackIDs, rules: rules, using: &rng)
                .reenter(rules: rules, plays: rules.onReturn == .newCycle ? plays(for: rules) : [:], using: &rng)
        } else {
            state = QueueState(trackIDs: trackIDs, rules: rules, plays: plays(for: rules), using: &rng)
        }
        if let track, let jumped = state.jump(to: track, rules: rules) {
            state = jumped
        }
        load(state, in: playlist, playing: true)
    }

    /// The last playlist played, paused where it was left. Call once, at launch.
    public func restore() {
        guard let (playlist, queue) = attempt({ try database.lastPlayed() }) ?? nil else { return }
        load(queue, in: playlist, playing: false, played: false)
        restored = self.queue?.current.map { ($0, self.queue?.elapsed ?? 0) }
    }

    /// Another device's queue (plan D31), played there at `playedAt`, later than anything here; `trackIDs` are its
    /// playlist's tracks here, in natural order. Taken if nothing plays, or if what plays is what `restore()` loaded,
    /// for its first 20 seconds: a car plays it as it connects, before the sync that brings the other device's is back.
    /// It then plays on, from the other device's track and second.
    public func take(_ state: QueueState, of source: PlaylistSource, playedAt: Date, trackIDs: [TrackID]) {
        guard !wantsToPlay || isFreshRestore,
            let playlist = attempt({ try database.playlist(for: source, rules: defaultRules()) }),
            let id = playlist.id
        else { return }
        let state = state.reconcile(with: trackIDs, rules: playlist.rules, using: &rng)
        guard state.current != nil else { return }
        restored = nil
        attempt { try database.save(state, of: id, at: playedAt) }
        load(state, in: playlist, playing: wantsToPlay, played: false)
    }

    /// Whether what plays is what `restore()` loaded, within 20 seconds of where it was and never sought.
    private var isFreshRestore: Bool {
        guard let restored, queue?.current == restored.track else { return false }
        return abs(elapsed - restored.elapsed) < 20
    }

    /// Saves the second inside the current track. The rest of the queue is saved whenever it changes, so this is a
    /// one-number update, cheap enough for every 5 seconds even with a 10,000-track queue.
    public func save() {
        guard positionIsLive, let id = playlist?.id else { return }
        attempt { try database.saveElapsed(engine.elapsed, of: id, at: isFreshRestore ? nil : .now) }
    }

    /// Plays `track` from the current queue now (D10 `jump`: with shuffle, nothing unplayed is skipped).
    public func jump(to track: TrackID) {
        if isOutOfReach(track) { return sayOutOfReach(track) }
        guard let state = liveQueue()?.jump(to: track, rules: rules) else { return }
        load(state, playing: true)
    }

    /// After a rescan: the playing playlist's tracks are now `trackIDs`, in natural order (plan D10 reconcile). If the
    /// current track is gone, the next survivor takes its place at once; otherwise the music goes on and only what
    /// comes after it changes. Tracks downloaded since (plan D25), or whose file changed on the server (a retag, plan
    /// D8), take their new ID first: they aren't gone.
    public func reconcile(with trackIDs: [TrackID]) {
        let present = Set(trackIDs)
        for old in Set(queue?.trackIDs ?? []) where Blob.isProvisional(old) && !present.contains(old) {
            if let new = attempt({ try database.currentID(of: old) }) ?? nil { promoted(old, to: new) }
        }
        // A changed file's track was renamed in the saved queue, slot for slot (`LibraryDatabase.carry`).
        // ponytail: missed if this queue was saved again between the sync's rename and now; then it's a removed track.
        if let id = playlist?.id, let live = queue?.trackIDs,
            let saved = attempt({ try database.savedQueue(of: id) }) ?? nil, saved.trackIDs.count == live.count
        {
            // A track already in the queue isn't a rename: the saved queue is another order of the same playlist.
            let queued = Set(live)
            for (old, new) in zip(live, saved.trackIDs)
            where old != new && !present.contains(old) && present.contains(new) && !queued.contains(new) {
                promoted(old, to: new)
            }
        }
        guard let queue = liveQueue(), let id = playlist?.id else { return }
        let state = queue.reconcile(with: trackIDs, rules: rules, using: &rng)
        guard state.current != nil else { return pause() }  // nothing left to play
        // A rescan isn't a play: other devices go on taking the queue played latest (plan D31).
        if state.current != queue.current {
            return load(state, playing: wantsToPlay, played: false)
        }
        requeue(state, of: id, played: false)
    }

    // MARK: Up Next (plan D21): edits to what's left of this cycle; the track playing goes on.

    /// Reorders `upNext`, as a `List` move gives it.
    public func moveUpNext(_ offsets: IndexSet, to destination: Int) {
        editUpNext { $0.movingUpNext(offsets, to: destination) }
    }

    /// Takes tracks of `upNext` out of this cycle.
    public func removeUpNext(_ offsets: IndexSet) {
        editUpNext { $0.removingUpNext(offsets) }
    }

    /// Plays `track`, from the playing playlist, right after the current one.
    public func playNext(_ track: TrackID) {
        editUpNext { $0.playingNext(track) }
    }

    /// Plays what's loaded; nothing when nothing is (never played, or the playlist was deleted). A track not on this
    /// device is downloaded first (plan D25).
    public func play() {
        guard queue != nil else { return }
        if holdsCurrent {
            engine.play()
            fetchAhead()
        } else if fetching == nil, let queue {
            load(queue, playing: true)  // downloads it, or skips it if it's out of reach
        }
    }

    /// Pauses, or stops waiting for the current track's download: it goes on, and Play picks it up.
    public func pause() {
        fetching = nil
        engine.pause()
    }

    public func togglePlayPause() {
        wantsToPlay ? pause() : play()
    }

    /// The playlist of `source` was deleted, its saved queue with it. If it's the one playing, playback stops and
    /// nothing stays loaded, as before anything was played: there's no playlist left to save its queue under.
    public func forget(_ source: PlaylistSource) {
        guard playlist?.source == source else { return }
        engine.pause()
        positionIsLive = false
        (playlist, queue, upcoming, fetching, holdsCurrent) = (nil, nil, nil, nil, false)
        engine.refreshUpcoming()
        onChange?()
    }

    /// Next track. Repeat one doesn't hold a manual skip: it moves on as repeat all would, and stays on. At the end of
    /// the queue with repeat off it stops, as when the last track ends.
    public func next() {
        guard let queue = liveQueue() else { return }
        let state = rules.repeatMode == .one ? after(queue, rules: rules.repeat(.all)) : upcoming
        guard let state else { return stop() }
        load(state, playing: wantsToPlay)
    }

    /// Goes back one track in its first 3 seconds (D10 `previous`, which loops with repeat and no shuffle). After them,
    /// or with no track before it, restarts the current one.
    public func previous() {
        guard let queue = liveQueue() else { return }
        var back = queue.previous(rules: rules)
        // Past the tracks out of reach (plan D25), at most once around. Snapshot unstored blobs once if we skip.
        var unstored: Set<TrackID>?
        for _ in queue.order {
            guard let state = back, let track = state.current, isOutOfReach(track, unstored: &unstored) else { break }
            back = state.previous(rules: rules)
        }
        if elapsed <= 3, let back, back.current.map({ isOutOfReach($0, unstored: &unstored) }) == false {
            load(back, playing: wantsToPlay)
        } else {
            countPlay()  // past half before the restart: that listen counts
            seek(to: 0)
            playCounted = false  // and the restart is a new one
        }
    }

    /// Before a track not on this device arrives (plan D25), where it will start.
    public func seek(to time: TimeInterval) {
        restored = nil  // the user's choice: no other device's queue takes its place
        guard holdsCurrent else {
            queue?.elapsed = time
            return
        }
        engine.seek(to: time)
    }

    public func setShuffle(_ on: Bool) {
        guard var rules = playlist?.rules else { return }
        rules.shuffle = on
        setRules(rules)
    }

    public func setRepeat(_ mode: RepeatMode) {
        guard var rules = playlist?.rules else { return }
        rules.repeatMode = mode
        setRules(rules)
    }

    /// New rules for the playlist of `source` (the playing one when nil), saved; a playlist never played is created
    /// with them. On the playing one they apply at once: shuffle reorders what's left, as `setShuffle` does. A change
    /// to `includeSubfolders` changes its tracks: follow it with `reconcile(with:)`.
    public func setRules(_ rules: PlaybackRules, of source: PlaylistSource? = nil) {
        guard var playlist, source == nil || source == playlist.source else {
            guard let source, var other = attempt({ try database.playlist(for: source, rules: rules) }) else { return }
            other.rules = rules
            attempt { try database.update(other) }
            return
        }
        // A new order at once, as `setShuffle` draws, also for least played first turned on or off while shuffled.
        if rules.shuffle != playlist.rules.shuffle
            || (rules.shuffle && rules.leastPlayedFirst != playlist.rules.leastPlayedFirst)
        {
            queue = liveQueue()?.setShuffle(rules.shuffle, plays: plays(for: rules), using: &rng)
        }
        playlist.rules = rules
        update(playlist)
    }

    /// The ReplayGain mode of the playlist playing (D12). Shuffle switched on or off applies from the next track, as a
    /// jump in the middle of one would be heard.
    public var replayGainMode: ReplayGain.Mode { rules.replayGainMode }

    /// The setting turned on or off: applied at once to the track playing, to hear the difference, and the queued one.
    public func replayGainChanged() {
        engine.settle()
        if let id = queue?.current, let item = playable(id, rules: rules) { engine.setVolume(item.volume) }
        engine.refreshUpcoming()
    }

    // MARK: Internals

    /// The queue as it is now. First an advance the engine hasn't reported yet (a command right as a track ends), so
    /// it's the queue of the track playing; then the engine's second in it, as `queue.elapsed` only changes on a load
    /// and a track played for a while must not look unstarted to `jump`. Every command that reads the queue starts here.
    private func liveQueue() -> QueueState? {
        engine.settle()
        guard var queue else { return nil }
        if positionIsLive { queue.elapsed = engine.elapsed }
        return queue
    }

    /// Playing, or waiting for the current track's download to play it.
    private var wantsToPlay: Bool { engine.isPlaying || fetching != nil }

    /// Plays `state`, of `playlist` when it's another one. Changes nothing if its track can't be loaded, so the
    /// queue of one playlist is never saved under another. A track not on this device is downloaded first, to play
    /// (plan D25), or once Play is pressed. `played` false keeps when the queue was last played (`persist`).
    private func load(_ state: QueueState, in playlist: Playlist? = nil, playing: Bool, played: Bool = true) {
        // The rules of the playlist it plays in: `self.playlist` is still the one being left (or none, on a restore).
        var state = state
        if let track = state.current, case let id = latest(track), id != track { state = state.renaming(track, to: id) }
        if playing, let track = state.current, isOutOfReach(track) {
            // Skipped (plan D25). Not when paused: a restore at launch offline keeps its place.
            guard let next = after(state, rules: playlist?.rules ?? rules) else {
                notice = Notice(kind: .nothingDownloaded, track: nil, error: downloadBlocked(track))
                return
            }
            state = next
        }
        guard let track = state.current else { return }
        let item = playable(track, rules: playlist?.rules ?? rules)
        // Not on this device (plan D25): downloaded as it plays. Paused, kept even out of reach: a restore offline.
        guard item != nil || (attempt { try database.blob(track) } ?? nil)?.stored == false else { return }
        countPlay()  // the track being left, if it played past half since the last 5-second check
        if let playlist { self.playlist = playlist }
        queue = state
        trackChanged()
        upcoming = after(state, rules: rules)
        positionIsLive = false
        fetching = nil
        holdsCurrent = item != nil
        if let item {
            engine.load(item.url, volume: item.volume, at: state.elapsed)
            playing ? engine.play() : engine.pause()
        } else {
            engine.pause()
            if playing { fetchCurrent() }
        }
        // The property, not the parameter: that one is nil for a skip, a jump or a rescan within the playlist.
        if let id = self.playlist?.id { persist(state, of: id, played: played) }
        if played { restored = nil }
        if playing { fetchAhead() }  // not for a restore at launch, which may never play
        onChange?()
    }

    /// Whether `track` has no file here but can be downloaded now (plan D25).
    private func isOnServer(_ track: TrackID) -> Bool {
        fetch != nil && (attempt { try database.blob(track) } ?? nil)?.stored == false && downloadBlocked(track) == nil
    }

    /// Whether `track` has no file here and can't be downloaded now (plan D25): it's skipped.
    private func isOutOfReach(_ track: TrackID) -> Bool {
        (attempt { try database.blob(track) } ?? nil)?.stored == false
            && (fetch == nil || downloadBlocked(track) != nil)
    }

    /// Same check during a queue scan: uses a lazily-loaded in-memory set of unstored blobs so skipping thousands of
    /// unavailable tracks does at most one SQLite read instead of one per track.
    private func isOutOfReach(_ track: TrackID, unstored: inout Set<TrackID>?) -> Bool {
        let missing: Bool
        if let unstored {
            missing = unstored.contains(track)
        } else {
            missing = (attempt { try database.blob(track) } ?? nil)?.stored == false
            if missing { unstored = attempt { try database.notDownloadedIDs() } ?? [] }
        }
        return missing && (fetch == nil || downloadBlocked(track) != nil)
    }

    private func sayOutOfReach(_ track: TrackID) {
        notice = Notice(kind: .notDownloaded, track: title(of: track), error: downloadBlocked(track))
    }

    private func title(of track: TrackID) -> String? {
        (attempt { try database.track(track) } ?? nil)?.title
    }

    /// Downloads the current track, then plays it from where it was left. If it fails, it stays paused and says why;
    /// paused or skipped meanwhile, it's only kept for later.
    private func fetchCurrent() {
        guard let fetch, let track = queue?.current else { return }
        fetching = track
        notice = nil
        Task {
            do {
                let id = try await fetch(track)
                promoted(track, to: id)
                guard fetching == id, let queue, queue.current == id else { return }
                load(queue, playing: true)
            } catch {
                log.error("Couldn't download track \(track): \(error)")
                guard fetching == track else { return }
                fetching = nil
                notice = Notice(kind: .couldNotPlay, track: title(of: track), error: error)
            }
        }
    }

    /// Downloads the next two tracks if they aren't on this device, so they play without a wait, and gapless. Only
    /// while something plays or is about to.
    private func fetchAhead() {
        guard let fetch, let upcoming else { return }
        for track in ([upcoming.current].compactMap { $0 } + upcoming.upNext.prefix(1))
        where !fetchingAhead.contains(track) && isOnServer(track) {
            fetchingAhead.insert(track)
            Task {
                defer { fetchingAhead.remove(track) }
                do {
                    promoted(track, to: try await fetch(track))
                } catch {
                    log.error("Couldn't download track \(track) ahead: \(error)")
                }
            }
        }
    }

    /// `old` is known as `new` now, downloaded (plan D25) or its file changed (plan D8): the queue here follows the
    /// one saved, which the import renamed. Queued next, the engine can have it now.
    private func promoted(_ old: TrackID, to new: TrackID) {
        guard old != new else { return }
        renamed[old] = new
        queue = queue?.renaming(old, to: new)
        upcoming = upcoming?.renaming(old, to: new)
        if fetching == old { fetching = new }
        if holdsCurrent && upcoming?.current == new { engine.refreshUpcoming() }
    }

    /// `track`'s ID now: a provisional one a sync downloaded meanwhile (plan D25) is renamed here as it was in the
    /// database, as it comes up, not only once the sync ends (`reconcile`).
    private func latest(_ track: TrackID) -> TrackID {
        guard Blob.isProvisional(track), (attempt { try database.blob(track) } ?? nil) == nil,
            let id = attempt({ try database.currentID(of: track) }) ?? nil
        else { return track }
        promoted(track, to: id)
        return id
    }

    /// The queue after `state`'s current track, past the tracks out of reach (plan D25); nil if none is left. Play
    /// counts are read only when it ends a cycle, the one time a new order is drawn.
    private func after(_ state: QueueState, rules: PlaybackRules) -> QueueState? {
        var state = state
        var unstored: Set<TrackID>?
        // Twice around at most: a new cycle may start partway.
        for _ in 0...(2 * state.order.count) {
            let endsCycle = state.position + 1 >= state.order.count && rules.repeatMode != .one
            guard var next = state.next(rules: rules, plays: endsCycle ? plays(for: rules) : [:], using: &rng) else {
                return nil
            }
            guard var track = next.current else { return next }
            // Skip the per-track DB promotion lookup if we already know this provisional ID is still an unstored blob.
            if unstored?.contains(track) != true, case let id = latest(track), id != track {
                (next, track) = (next.renaming(track, to: id), id)
            }
            guard isOutOfReach(track, unstored: &unstored) else { return next }
            state = next
        }
        return nil
    }

    /// Tracks not on this device came in or out of reach (plan D25): what plays next is chosen again.
    public func availabilityChanged() {
        guard let queue = liveQueue() else { return }
        upcoming = after(queue, rules: rules)
        if holdsCurrent { engine.refreshUpcoming() }
        if isPlaying { fetchAhead() }
    }

    /// Each track's plays when `rules` shuffle the least played first (Phase 10); empty otherwise: an even shuffle.
    private func plays(for rules: PlaybackRules) -> [TrackID: Int] {
        guard rules.shuffle, rules.leastPlayedFirst else { return [:] }
        return attempt { try database.allPlays() } ?? [:]
    }

    private func editUpNext(_ change: (QueueState) -> QueueState?) {
        guard let queue = liveQueue(), let id = playlist?.id, let state = change(queue) else { return }
        requeue(state, of: id)
    }

    /// A new order after the current track: saved, and the engine queues its next track. The current one goes on.
    private func requeue(_ state: QueueState, of playlistID: Int64, played: Bool = true) {
        queue = state
        persist(state, of: playlistID, played: played)
        upcoming = after(state, rules: rules)
        engine.refreshUpcoming()
    }

    /// New rules: saved, and the upcoming track recomputed with them.
    private func update(_ playlist: Playlist) {
        self.playlist = playlist
        attempt { try database.update(playlist) }
        // Shuffle may have changed the order. Rules, maybe another device's, aren't a play (plan D31).
        if let queue = liveQueue(), let id = playlist.id {
            persist(queue, of: id, played: false)
        }
        upcoming = queue.flatMap { after($0, rules: rules) }
        engine.refreshUpcoming()
        onChange?()
    }

    // ponytail: the whole queue is encoded and written on the main thread at each track change. For 20,000 tracks:
    // 6 ms on a Mac (`make bench`) and 7.8 ms median, 15 ms worst, on an iPhone 16 Pro Max (release build), so at
    // most a frame or two, at a moment the UI is usually idle. Writing it off the main thread (GRDB `asyncWrite`) would
    // let a read right after it, on another `DatabasePool` connection, see the previous queue.
    /// Saves the queue, played now; `played` false keeps when it was last played: other devices take the queue played
    /// latest (plan D31), and a restore, a rescan or new rules aren't plays.
    private func persist(_ queue: QueueState, of playlistID: Int64, played: Bool = true) {
        attempt { try database.save(queue, of: playlistID, at: played ? .now : nil) }
    }

    /// Runs a database call; a failure is logged, and playback goes on without that save or read.
    @discardableResult
    private func attempt<T>(_ body: () throws -> T) -> T? {
        do {
            return try body()
        } catch {
            log.error("Database: \(error)")
            return nil
        }
    }

    /// End of the queue: back to the start of a new cycle (reshuffled, not starting with the track just played), paused.
    private func stop() {
        guard let state = queue.flatMap({ after($0, rules: rules.repeat(.all)) }) else { return }
        engine.pause()
        load(state, playing: false)
    }

    /// Counts one play of the current track, once per listen: when it ends (`ended`), else once half of it has played.
    /// Checked every 5 seconds while playing and when leaving the track.
    ///
    /// ponytail: the halfway mark is the position, not the time listened, so a seek past half counts, and a resumed
    /// track already past half counts again after a relaunch. Tracking time listened would fix both.
    private func countPlay(ended: Bool = false) {
        guard !playCounted, let track = queue?.current,
            ended || (positionIsLive && currentDuration > 0 && engine.elapsed >= currentDuration / 2)
        else { return }
        playCounted = true
        attempt { try database.recordPlay(of: track, at: .now) }
    }

    /// A track's file and the volume to play it at under `rules`, nil if it's gone.
    private func playable(_ id: TrackID, rules: PlaybackRules) -> (url: URL, volume: Float)? {
        guard let url = trackURL(id) else { return nil }
        guard usesReplayGain(), let track = attempt({ try database.track(id) }) ?? nil else { return (url, 1) }
        return (url, ReplayGain(tags: track.tags).volume(rules.replayGainMode))
    }

    /// A new track is current, or the same one again (repeat one): a new listen.
    private func trackChanged() {
        playCounted = false
        currentDuration = queue?.current.flatMap { id in attempt { try database.track(id) } ?? nil }?.duration ?? 0
    }

    private func handle(_ event: PlaybackEvent) {
        switch event {
        case .advanced:
            countPlay(ended: true)
            queue = upcoming
            trackChanged()
            upcoming = queue.flatMap { after($0, rules: rules) }
            positionIsLive = true
            if let queue, let id = playlist?.id { persist(queue, of: id) }
            fetchAhead()
        case .ended:
            countPlay(ended: true)
            // The next track wasn't on this device yet, so the engine had nothing queued (plan D25).
            if let next = upcoming, let track = next.current, isOnServer(track) { return load(next, playing: true) }
            return stop()
        case .failed:
            log.error("Couldn't play track \(self.queue?.current ?? "?")")
            playCounted = true  // not a listen: the `advanced` or `ended` that follows counts nothing
            return
        case .playingChanged:
            isPlaying = engine.isPlaying
            positionIsLive = positionIsLive || isPlaying
            if !isPlaying { save() }  // maybe the last moment before iOS ends the app, as when a car is switched off
        case .timeJumped:
            positionIsLive = true
        }
        onChange?()
    }
}

extension PlaybackRules {
    fileprivate func `repeat`(_ mode: RepeatMode) -> PlaybackRules {
        var rules = self
        rules.repeatMode = mode
        return rules
    }
}

extension PlaybackRules {
    /// ReplayGain (D12): the album's gain when the playlist plays in order, so an album keeps its quiet and loud songs;
    /// the track's own when shuffled.
    var replayGainMode: ReplayGain.Mode { shuffle ? .track : .album }
}
