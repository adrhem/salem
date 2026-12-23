import Network
import OSLog
import Observation
import SalemCore
import SalemLibrary
import SalemPlayback
import SalemSourceHTTP
import SalemSync
import SwiftUI

#if os(iOS)
    import UIKit
    typealias PlatformAppDelegate = UIApplicationDelegate
#else
    import AppKit
    typealias PlatformAppDelegate = NSApplicationDelegate
#endif

/// Process-level composition root (plan D5).
///
/// iOS can launch Salem with only the CarPlay scene and never create the phone UI scene,
/// so shared state (library, playlists, queue, player) is created and restored here, not in a scene.
/// Views read it as `AppDelegate.shared`, not from the environment: a view torn down mid-update (a context menu's
/// Play, a row a sync removed) could read an environment that no longer held it, and SwiftUI stopped the app.
@MainActor
@Observable
final class AppDelegate: NSObject, PlatformAppDelegate {
    /// The one instance, set before any scene or window (`launch`): with `@UIApplicationDelegateAdaptor`,
    /// `UIApplication.shared.delegate` is SwiftUI's own object, not this one.
    private(set) static var shared: AppDelegate!
    /// Goes up after every scan or sync that changed the library, so views reload what they show from it.
    private(set) var libraryRevision = 0
    /// Goes up after a playlist's rules change, so its screen updates Play / Resume.
    private(set) var rulesRevision = 0
    /// The folders hidden from albums (plan D19), loaded at launch.
    private(set) var hiddenFromAlbums: Set<Folder> = []
    /// The tracks only on their server (plan D25), loaded with the library: views dim those out of reach.
    private(set) var notDownloaded: Set<TrackID> = []
    /// Downloaded Only (plan D35): lists and what plays leave out what isn't on this device. This device's (D15).
    var downloadedOnly = UserDefaults.salem.bool(for: .downloadedOnly) {
        didSet {
            UserDefaults.salem.set(downloadedOnly, for: .downloadedOnly)
            Task { await libraryChanged() }  // views reload, and the queue playing follows
        }
    }
    /// The playlists on the Playlists shelf (plan D20), loaded at launch.
    private(set) var listed: Set<PlaylistSource> = []
    /// The folders, albums and custom playlists kept downloaded from the library (plan D25), and the folders each
    /// server keeps (Sources): what menus and lists show as kept.
    var kept: Set<PlaylistSource> = []
    /// What's kept with other playlists kept, though not itself: an album in a kept folder, a folder of kept albums.
    var keptIndirectly: Set<PlaylistSource> = []
    var serversKeptFolders: [SourceID: [RemotePath]] = [:]
    /// The Playlists shelf: custom playlists and the folders added to it, the latest played first.
    private(set) var shelfPlaylists: [PlaylistSummary] = []
    /// The custom playlists, the latest played first: what "Add to Playlist" offers.
    var customPlaylists: [PlaylistSummary] {
        shelfPlaylists.filter { if case .custom = $0.source { true } else { false } }
    }
    /// A user-initiated library or server save failed: `RootView` shows it.
    var actionFailure: String?
    /// Focused coordinators owned by the composition root.
    @ObservationIgnored let devices = DeviceSyncCoordinator()
    @ObservationIgnored let opener = FileOpener()
    @ObservationIgnored let servers = ServerStore()
    /// Nil only if the library couldn't be opened at launch (logged).
    @ObservationIgnored private(set) var scanner: LibraryScanner?
    /// Nil like `scanner`. Restored at launch, paused where it was left (plan D10). Observable itself.
    @ObservationIgnored private(set) var player: PlaybackController?
    /// The visualizer (D24) reads the tap straight from the engine.
    @ObservationIgnored private(set) var engine: AVQueuePlayerEngine?
    @ObservationIgnored private var systemControls: SystemControls?
    /// Nil like `scanner`, and in the synthetic library: scans Documents and syncs the servers, one job at a time.
    @ObservationIgnored private(set) var sync: SyncCenter?
    @ObservationIgnored private var downloads: DownloadSession?
    @ObservationIgnored private let network = NWPathMonitor()
    #if os(macOS)
        /// Opens the Mac's windows from AppKit's menus: a library window hands it over as it appears (`MacRoot`).
        @ObservationIgnored var openWindow: OpenWindowAction?
        /// The Mac's output devices, for the toolbar's menu (plan D30).
        let outputDevices = OutputDevices()
        /// The output device picked in the toolbar (its UID), or nil for the system's output; remembered (D15).
        var outputDevice = UserDefaults.salem.string(for: .outputDevice) {
            didSet { UserDefaults.salem.set(outputDevice, for: .outputDevice) }
        }
        /// Where music plays now: the device picked while it's connected, else the system's output (nil).
        var outputRoute: OutputDevice? { OutputDevice.route(outputDevice, among: outputDevices.all) }
    #endif
    @ObservationIgnored private let log = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "Salem", category: "library")
    /// `--profile <name>` (the Mac's betas, `make run-mac ARGS="--profile dev"`): a library and settings of its own,
    /// so a build in development never touches the everyday one. Documents (On This Mac) and the Keychain are shared,
    /// and a profile never deletes a password.
    nonisolated static let profile: String? = {
        let arguments = ProcessInfo.processInfo.arguments
        guard let flag = arguments.firstIndex(of: "--profile"), arguments.indices.contains(flag + 1) else { return nil }
        return arguments[flag + 1]
    }()

    /// `make run-synthetic` (debug builds only): a made-up 20,000-track library, rows without audio, for performance
    /// checks. It lives in its own folder, so the real library is never touched, and Documents isn't scanned: the
    /// scan would remove the made-up tracks (they aren't in Documents) and import the real ones.
    private let isSynthetic: Bool = {
        #if DEBUG
            ProcessInfo.processInfo.arguments.contains("--synthetic-library")
        #else
            false
        #endif
    }()

    #if os(iOS)
        func application(
            _ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?
        ) -> Bool {
            launch()
            application.registerForRemoteNotifications()  // silent pushes from iCloud: no permission asked
            return true
        }

        /// The Home Screen's icon, as picked in Appearance (plan D36); the system confirms the change in an alert.
        func showIcon() {
            let name = IconChoice.current.alternateName
            guard UIApplication.shared.alternateIconName != name else { return }
            Task {
                do { try await UIApplication.shared.setAlternateIconName(name) } catch {
                    log.error("App icon: \(error)")
                }
            }
        }

        /// Another device synced through iCloud (plan D31): this one syncs, woken in the background if needed.
        func application(
            _ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any]
        ) async -> UIBackgroundFetchResult {
            guard DeviceSyncCoordinator.isDevicesPush(userInfo) else { return .noData }
            devices.sync()
            await devices.waitForSync()  // the one asked for after a running send too
            return .newData
        }

        /// The system woke the app for its downloads, all finished (in staging): a sync stores them.
        func application(
            _ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
            completionHandler: @escaping () -> Void
        ) {
            // UIKit's handler isn't marked Sendable; it's called on the main thread, as UIKit expects.
            nonisolated(unsafe) let handler = completionHandler
            downloads?.onEventsDelivered { handler() }
            Task { await sync?.syncAll() }
        }
    #endif

    func launch() {
        Self.shared = self
        configureCoordinators()
        do {
            // Application Support/Library: library.sqlite, blobs/ (the audio) and artwork/.
            let library = URL.applicationSupportDirectory.appending(
                path: isSynthetic ? "Library-synthetic" : Self.profile.map { "Library-\($0)" } ?? "Library")
            try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
            // Music doesn't belong in iCloud backups: it would eat the user's quota (plan D8). A failure here is
            // logged, not fatal: the library still opens.
            for var url in [library, URL.documentsDirectory] {
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                do { try url.setResourceValues(values) } catch { log.error("Backup exclusion: \(error)") }
            }
            let database = try LibraryDatabase.open(at: library.appending(path: "library.sqlite"))
            let blobs = BlobStore(directory: library.appending(path: "blobs"))
            let artwork = ArtworkStore(directory: library.appending(path: "artwork"))
            if isSynthetic {
                try database.fillSynthetic()  // first launch only: a filled one is left as it is
                // Covers to decode while scrolling; the first launch writes them in the background (seconds).
                Task.detached(priority: .utility) { [log] in
                    do { try artwork.fillSynthetic(for: database) } catch { log.error("Synthetic covers: \(error)") }
                }
            }
            let scanner = LibraryScanner(database: database, blobs: blobs, artwork: artwork)
            self.scanner = scanner
            // Made-up tracks have no file: playing them would fail and skip through the whole queue, saving it and
            // counting a play at every skip. With no URL, Play does nothing.
            let synthetic = isSynthetic
            let engine = AVQueuePlayerEngine()
            self.engine = engine
            let player = PlaybackController(
                engine: engine, database: database,
                // A track on demand has no file until it's downloaded (plan D25).
                trackURL: { [log] id in
                    guard !synthetic else { return nil }
                    do {
                        return try database.blob(id).flatMap { $0.stored ? blobs.url(for: $0) : nil }
                    } catch {
                        log.error("Track URL: \(error)")
                        return nil
                    }
                })
            player.defaultRules = { .appDefaults }
            player.usesReplayGain = { Self.replayGain }
            systemControls = SystemControls(controller: player, database: database, artwork: artwork)
            self.player = player
            Task {
                // Its top folder shows this name: given at every launch, it follows the user's language (plan D28).
                _ = await read("Documents source") { try await $0.documentsSource(named: Self.deviceSourceName) }
                hiddenFromAlbums = await read("Hidden folders") { try await $0.foldersHiddenFromAlbums() } ?? []
                notDownloaded = await read("Not downloaded") { try await $0.notDownloaded() } ?? []
                await reloadPlaylists()
                _ = read("Move kept folders") { try $0.moveServersKeptFolders(rules: .appDefaults) }
                await reloadKept()
            }
            if !isSynthetic { startSync(scanner, in: library) }
            #if os(macOS)
                route(engine, of: player)
                matchSampleRate(of: player)
            #endif
            player.restore()  // after `startSync`: what plays next depends on what can be downloaded (plan D25)
            devices.sendPlaying(player)
        } catch {
            log.fault("Couldn't open the library: \(error)")
        }
    }

    private func configureCoordinators() {
        servers.configure(
            scanner: { [weak self] in self?.scanner },
            sync: { [weak self] in self?.sync },
            downloads: { [weak self] in self?.downloads }
        )
        opener.configure(
            scanner: { [weak self] in self?.scanner },
            sync: { [weak self] in self?.sync },
            play: { [weak self] source, track, newCycle in
                await self?.play(source, startingAt: track, newCycle: newCycle)
            }
        )
        devices.configure(
            isSynthetic: isSynthetic,
            database: { [weak self] in self?.scanner?.database },
            downloads: { [weak self] in self?.downloads },
            player: { [weak self] in self?.player },
            playableTrackIDs: { [weak self] source in await self?.playableTrackIDs(of: source) },
            onChanges: { [weak self] changes in await self?.otherDevicesChanged(changes) },
            openChangesWindow: { [weak self] in
                #if os(macOS)
                    NSApp.activate()
                    self?.openWindow?(id: MacWindow.changes)
                #endif
            }
        )
    }

    /// On launch and every return to the foreground: Documents (files may have been copied in meanwhile), and the
    /// servers not synced for 6 hours.
    func syncLibrary() {
        guard let sync else { return }
        Task { await sync.syncAll(olderThan: 6 * 3600) }
    }

    /// Runs a synchronous database query, logging any unexpected error instead of swallowing it.
    func read<T>(_ label: String, _ query: (LibraryDatabase) throws -> T) -> T? {
        guard let database = scanner?.database else { return nil }
        do {
            return try query(database)
        } catch is CancellationError {
            return nil
        } catch {
            log.error("\(label): \(error)")
            return nil
        }
    }

    func read<T>(_ label: String, _ query: (LibraryDatabase) throws -> T?) -> T? {
        guard let database = scanner?.database else { return nil }
        do {
            return try query(database)
        } catch is CancellationError {
            return nil
        } catch {
            log.error("\(label): \(error)")
            return nil
        }
    }

    /// Runs an async database query, logging any unexpected error instead of swallowing it.
    func read<T>(_ label: String, _ query: (LibraryDatabase) async throws -> T) async -> T? {
        guard let database = scanner?.database else { return nil }
        do {
            return try await query(database)
        } catch is CancellationError {
            return nil
        } catch {
            log.error("\(label): \(error)")
            return nil
        }
    }

    func read<T>(_ label: String, _ query: (LibraryDatabase) async throws -> T?) async -> T? {
        guard let database = scanner?.database else { return nil }
        do {
            return try await query(database)
        } catch is CancellationError {
            return nil
        } catch {
            log.error("\(label): \(error)")
            return nil
        }
    }

    /// Records a failed user-initiated save so `RootView` can alert the user.
    func reportFailure(_ label: String, _ error: any Error) {
        log.error("\(label): \(error)")
        actionFailure = message(for: error)
    }

    /// Pull to refresh: Documents again, retrying files that failed before, then every server. Returns once Documents
    /// is done: a server's sync can take long, and its progress shows in Sources.
    func refresh() async {
        guard let sync, let sources = await read("Refresh sources", { try await $0.sources() }) else { return }
        for source in sources where source.kind != .documents {
            Task { await sync.sync(source) }
        }
        if let documents = sources.first(where: { $0.kind == .documents }) {
            await sync.sync(documents, retryingFailures: true)
        }
    }

    /// The background download session, created now, at launch, so the system can hand over downloads that finished
    /// while the app was gone; the sync center; and the network monitor that resumes a sync once there's a connection.
    private func startSync(_ scanner: LibraryScanner, in library: URL) {
        let configuration = URLSessionConfiguration.background(
            withIdentifier: "\(Bundle.main.bundleIdentifier ?? "Salem").downloads\(Self.profile.map { ".\($0)" } ?? "")"
        )
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false  // the user asked for it: don't wait for a charger
        let downloads = DownloadSession(configuration: configuration, staging: library.appending(path: "staging"))
        // Tracks played on demand (plan D25) download in the foreground, as the music plays: a server out of reach
        // fails at once, where the background session would wait for it.
        let playing = URLSessionConfiguration.default
        playing.timeoutIntervalForRequest = 15
        let onDemand = DownloadSession(configuration: playing, staging: library.appending(path: "staging-on-demand"))
        func remote(downloading downloads: DownloadSession) -> (Source) throws -> any RemoteSource {
            { source in
                guard let url = source.url else { throw RemoteSourceError.unauthorized }
                return try ServerStore.remote(
                    source.kind, url: url, user: source.user, password: try ServerStore.password(of: source),
                    wifiOnly: Self.wifiOnly, downloads)
            }
        }
        let paused = UserDefaults.salem.array(for: .pausedSources) as? [SourceID] ?? []
        let sync = SyncCenter(
            library: scanner, documents: .documentsDirectory, paused: Set(paused),
            makeRemote: remote(downloading: downloads))
        sync.makePlayingRemote = remote(downloading: onDemand)
        player?.fetch = { [weak sync] track in
            guard let sync else { throw CancellationError() }
            return try await sync.download(track)
        }
        player?.downloadBlocked = { [weak sync] in sync?.downloadBlocked($0) }
        sync.wifiOnly = Self.wifiOnly
        sync.cacheLimit = Self.cacheLimit
        sync.keepInCache = { [weak self] in self?.player?.playingSoon ?? [] }
        sync.onAvailabilityChanged = { [weak self] in self?.player?.availabilityChanged() }
        sync.onPausedChanged = { UserDefaults.salem.set(Array($0), for: .pausedSources) }
        sync.keepAlive = { cancel in
            let time = BackgroundTime("Library sync", onExpiry: cancel)
            return { time.end() }
        }
        sync.onLibraryChanged = { [weak self] in await self?.libraryChanged() }
        network.pathUpdateHandler = Self.pathHandler(for: sync)
        network.start(queue: .global(qos: .utility))
        (self.downloads, self.sync) = (downloads, sync)
    }

    /// Built outside the main actor: the monitor calls it on its own queue (a closure made in a main-actor method
    /// would be isolated to it, and stop the app there).
    private nonisolated static func pathHandler(for sync: SyncCenter) -> @Sendable (NWPath) -> Void {
        { path in
            let (available, expensive) = (path.status == .satisfied, path.isExpensive)
            Task { @MainActor in sync.networkChanged(available: available, expensive: expensive) }
        }
    }

    /// Whether `folder` is hidden from albums, on its own or with a folder it's in.
    func isHiddenFromAlbums(_ folder: Folder) -> Bool {
        FolderChoice(hiddenFromAlbums.filter { $0.sourceID == folder.sourceID }.map(\.path)).covers(folder.path)
    }

    /// Hides a folder from albums, or shows it again: albums reload, and an album playing follows.
    func setHiddenFromAlbums(_ folder: Folder, _ hidden: Bool) async {
        guard let database = scanner?.database else { return }
        do {
            try await database.setHiddenFromAlbums(folder, hidden)
            hiddenFromAlbums = try await database.foldersHiddenFromAlbums()
        } catch {
            reportFailure("Hide from albums", error)
        }
        await libraryChanged()
    }

    /// Adds a playlist to the Playlists shelf or takes it off (plan D20); its rules and queue stay.
    func setListed(_ source: PlaylistSource, _ on: Bool) async {
        guard let database = scanner?.database else { return }
        do {
            try database.setListed(on, source, rules: .appDefaults)
            await reloadPlaylists()
        } catch {
            reportFailure("Playlists shelf", error)
        }
    }

    /// A new custom playlist, with the app's default rules, on the Playlists shelf (plan D20), holding `addition`.
    func createPlaylist(named name: String, adding addition: Addition? = nil) async {
        guard let database = scanner?.database else { return }
        do {
            let playlist = try database.createPlaylist(named: name, rules: .appDefaults)
            if let addition { try database.add(await trackIDs(of: addition), to: playlist.source) }
            await reloadPlaylists()
        } catch {
            reportFailure("New playlist", error)
        }
    }

    /// Adds tracks at the end of a custom playlist, but none it already has; if it's playing, its queue takes them.
    func add(_ addition: Addition, to playlist: PlaylistSource) async {
        do {
            try scanner?.database.add(await trackIDs(of: addition), to: playlist)
        } catch {
            reportFailure("Add to playlist", error)
        }
        await libraryChanged()
    }

    /// A custom playlist's tracks are now `trackIDs`, after a reorder or a removal. Playing, its queue follows: without
    /// shuffle in the new order, on the same track (plan D10 reconcile).
    func setTracks(_ trackIDs: [TrackID], of playlist: PlaylistSource) async {
        do {
            try scanner?.database.setTracks(trackIDs, of: playlist)
        } catch {
            reportFailure("Edit playlist", error)
        }
        await libraryChanged()
    }

    /// The tracks of `addition`: a folder's as it plays (with its subfolders or not), an album's in disc order, a
    /// custom playlist's all of them, even those not on this iPhone; whatever Downloaded Only hides. With `playable`,
    /// what it plays.
    private func trackIDs(of addition: Addition, playable: Bool = false) async -> [TrackID] {
        switch addition {
        case .tracks(let ids): return ids
        case .playlist(let source):
            if playable { return await playableTrackIDs(of: source) ?? [] }
            if case .custom = source {
                return await read("Custom track IDs") { try await $0.customTrackIDs(of: source) } ?? []
            }
            let rules = read("Saved playlist rules") { try $0.savedPlaylist(for: source) }?.rules ?? .appDefaults
            return await read("Playlist track IDs") {
                try await $0.trackIDs(of: source, includeSubfolders: rules.includeSubfolders)
            } ?? []
        }
    }

    /// What the playlist of `source` plays now, per its rules (subfolders or not, plan D10), and with Downloaded Only
    /// only what's on this device (plan D35); nil if it's gone.
    func playableTrackIDs(of source: PlaylistSource, _ rules: PlaybackRules? = nil) async -> [TrackID]? {
        let rules = rules ?? read("Saved playlist rules") { try $0.savedPlaylist(for: source) }?.rules ?? .appDefaults
        return await read("Playable track IDs") {
            try await $0.trackIDs(of: source, includeSubfolders: rules.includeSubfolders)?.filter(lists)
        }
    }

    /// Whether views list `track`: every one, or with Downloaded Only those on this device (plan D35).
    func lists(_ track: TrackID) -> Bool {
        !downloadedOnly || !notDownloaded.contains(track)
    }

    private func reloadPlaylists() async {
        listed = await read("Listed sources") { try await $0.listedSources() } ?? listed
        shelfPlaylists =
            await read("Listed playlists") { try await $0.listedPlaylists(downloadedOnly: downloadedOnly) }
            ?? shelfPlaylists
    }

    func renamePlaylist(_ source: PlaylistSource, to name: String) async {
        do {
            try scanner?.database.renamePlaylist(source, to: name)
            libraryRevision += 1  // shelves and its screen show the new name
            await reloadPlaylists()
        } catch {
            reportFailure("Rename playlist", error)
        }
    }

    /// Deletes a custom playlist; if it's playing, playback stops first, so nothing is saved under it afterwards.
    func deletePlaylist(_ source: PlaylistSource) async {
        guard let database = scanner?.database else { return }
        player?.forget(source)
        do {
            try database.deletePlaylist(source)
            await reloadPlaylists()
        } catch {
            reportFailure("Delete playlist", error)
        }
    }

    /// Another device's changes came in (plan D31): servers it removed go with their music, those it added or changed
    /// sync, views reload, and the playing playlist follows its new rules.
    private func otherDevicesChanged(_ changes: LibraryDatabase.SharedChanges) async {
        for id in changes.removedSources {
            if let source = await read("Removed source", { try await $0.source(id) }) { await servers.remove(source) }
        }
        for id in changes.changedSources {
            if let source = await read("Changed source", { try await $0.source(id) }) {
                Task { await sync?.sync(source) }
            }
        }
        hiddenFromAlbums = await read("Hidden folders") { try await $0.foldersHiddenFromAlbums() } ?? hiddenFromAlbums
        await reloadPlaylists()
        if let player, let playlist = player.playlist,
            let rules = read("Saved playlist rules", { try $0.savedPlaylist(for: playlist.source) })?.rules,
            rules != playlist.rules
        {
            player.setRules(rules)
        }
        rulesRevision += 1
        await libraryChanged()
    }

    /// Views reload, and the queue playing follows its folder or album.
    private func libraryChanged() async {
        notDownloaded = await read("Not downloaded") { try await $0.notDownloaded() } ?? notDownloaded
        await reloadPlaylists()  // a folder no longer synced leaves the sidebar
        await reloadKept()
        libraryRevision += 1
        if let playlist = player?.playlist {
            await reconcilePlayer(with: playlist.source, playlist.rules)
        }
    }

    /// The period Most Played shows, as last picked (plan D23, D15); the shelf and CarPlay show it too.
    static var mostPlayedPeriod: PlayPeriod {
        UserDefaults.salem.string(for: .mostPlayedPeriod).flatMap(PlayPeriod.init) ?? .month
    }

    /// The ID the player knows `track` by: one just downloaded is renamed there before views reload (plan D25), so
    /// they compare their tracks to the queue through it.
    func playerID(_ track: TrackID) -> TrackID {
        player?.renamed[track] ?? track
    }

    /// Whether `track`, by the ID a view knows it by, is the player's current track.
    func isCurrent(_ track: TrackID) -> Bool {
        player?.queue?.current == playerID(track)
    }

    /// Whether `track` can play now: it's on this device, or it can be downloaded (plan D25). Views dim it otherwise.
    func canPlay(_ track: TrackID) -> Bool {
        !notDownloaded.contains(track) || (sync.map { $0.downloadBlocked(track) == nil } ?? false)
    }

    /// The Most Played the shelf and CarPlay show: the period playing, so its tile shows it playing, else `picked`.
    func shelfPeriod(picked: PlayPeriod = AppDelegate.mostPlayedPeriod) -> PlayPeriod {
        if case .mostPlayed(let period) = player?.playlist?.source { period } else { picked }
    }

    /// The source of the device's own Documents folder: "On This iPad", "On This Mac" (the catalog's variations).
    static var deviceSourceName: String { String(localized: "On This iPhone") }

    /// "Wi-Fi only" in Settings (plan D8.7, D15), on unless turned off.
    static var wifiOnly: Bool { UserDefaults.salem.bool(for: .wifiOnly, default: true) }

    /// "Cache Size" in Settings, in GB (plan D25, D15).
    static let cacheSizes = [1, 5, 10, 25, 50]
    static var cacheLimit: Int64 {
        Int64(UserDefaults.salem.integer(for: .cacheSizeGB, default: 10)) * 1_000_000_000
    }

    /// "ReplayGain" in Settings (plan D12, D15), on unless turned off.
    static var replayGain: Bool { UserDefaults.salem.bool(for: .replayGain, default: true) }

    /// Plays the playlist of `source` with what it holds now, per its rules (subfolders or not, plan D10): from
    /// `track`, or where its `onReturn` rule says.
    func play(_ source: PlaylistSource, startingAt track: TrackID? = nil, newCycle: Bool = false) async {
        guard let player else { return }
        let trackIDs = await trackIDs(of: .playlist(source), playable: true)
        guard !trackIDs.isEmpty else { return }
        player.play(trackIDs, in: source, startingAt: track, newCycle: newCycle)
        await reloadPlaylists()  // "Add to Playlist" lists the latest played first
    }

    /// The Shuffle button: turns the playlist's shuffle rule on and starts a new cycle, reshuffled (plan D10). Rules
    /// that shuffle already aren't saved: that would stamp them as an edit, and other devices would take them (D31).
    func shuffle(_ source: PlaylistSource) async {
        var rules = read("Saved playlist rules") { try $0.savedPlaylist(for: source) }?.rules ?? .appDefaults
        if !rules.shuffle {
            rules.shuffle = true
            await setRules(rules, of: source)
        }
        await play(source, newCycle: true)
    }

    /// A track found by search plays in its album (disc and track order), or in its folder without an album tag.
    func play(found track: Track) async {
        if let album = track.albumKey {
            await play(.album(id: album), startingAt: track.blobID)
        } else if let folder = await read("Track folder", { try await $0.folder(of: track.blobID) }) {
            await play(.folder(folder), startingAt: track.blobID)
        }
    }

    /// New rules for `source`'s playlist, from its settings sheet. The playing one follows them at once, including
    /// a change to `includeSubfolders`.
    func setRules(_ rules: PlaybackRules, of source: PlaylistSource) async {
        player?.setRules(rules, of: source)
        rulesRevision += 1
        await reconcilePlayer(with: source, rules)
    }

    /// Hands the playing queue its playlist's tracks as they are now, if `source` is what's playing.
    private func reconcilePlayer(with source: PlaylistSource, _ rules: PlaybackRules) async {
        guard let player, player.playlist?.source == source, let trackIDs = await playableTrackIDs(of: source, rules)
        else { return }
        player.reconcile(with: trackIDs)
    }

    /// Whether Play on `source` picks up where it was left: it's the playing playlist, or its saved queue comes back
    /// as it was (`onReturn` resume). The button then says Resume.
    func resumes(_ source: PlaylistSource) -> Bool {
        if player?.playlist?.source == source { return true }
        guard let playlist = read("Saved playlist", { try $0.savedPlaylist(for: source) }),
            playlist.rules.onReturn == .resume, let id = playlist.id
        else { return false }
        return read("Has saved queue") { try $0.hasSavedQueue(id) } ?? false
    }

    /// The queue a playlist screen lists its tracks by: the shuffled cycle that plays next, so the list shows the real
    /// order. Live while `source` plays; else `saved` (from `savedShuffledQueue`). Nil: natural order.
    func shownQueue(of source: PlaylistSource, saved: QueueState?) -> QueueState? {
        guard let player, player.playlist?.source == source else { return saved }
        return player.rules.shuffle ? player.queue : nil
    }

    /// The saved queue of `source` if it's shuffled and comes back as it was: `LibraryDatabase.savedShuffledQueue`.
    func savedShuffledQueue(of source: PlaylistSource) async -> QueueState? {
        await read("Saved shuffled queue") { try await $0.savedShuffledQueue(of: source) }
    }

    func track(_ id: TrackID) -> Track? {
        read("Track") { try $0.track(id) }
    }

    /// The 1,500 px cover, or the 600 px one for lists and the mini player (plan D16).
    func coverURL(of track: Track, thumbnail: Bool = false) -> URL? {
        coverURL(track.artworkID, thumbnail: thumbnail)
    }

    func coverURL(_ artworkID: String?, thumbnail: Bool = false) -> URL? {
        guard let artworkID, let artwork = scanner?.artwork else { return nil }
        return thumbnail ? artwork.thumbnailURL(for: artworkID) : artwork.url(for: artworkID)
    }
}

/// What an "Add to Playlist" menu adds: some tracks, or all of a folder's or an album's.
enum Addition: Hashable {
    case tracks([TrackID])
    case playlist(PlaylistSource)
}
