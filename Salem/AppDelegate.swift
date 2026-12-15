import Network
import OSLog
import Observation
import SalemCore
import SalemLibrary
import SalemPlayback
import SalemSourceHTTP
import SalemSourceSubsonic
import SalemSourceWebDAV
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
    var downloadedOnly = UserDefaults.salem.bool(forKey: AppDelegate.downloadedOnlyKey) {
        didSet {
            UserDefaults.salem.set(downloadedOnly, forKey: Self.downloadedOnlyKey)
            Task { await libraryChanged() }  // views reload, and the queue playing follows
        }
    }
    static let downloadedOnlyKey = "library.downloadedOnly"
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
        var outputDevice = UserDefaults.salem.string(forKey: AppDelegate.outputDeviceKey) {
            didSet { UserDefaults.salem.set(outputDevice, forKey: Self.outputDeviceKey) }
        }
        /// Where music plays now: the device picked while it's connected, else the system's output (nil).
        var outputRoute: OutputDevice? { OutputDevice.route(outputDevice, among: outputDevices.all) }
    #endif
    @ObservationIgnored private let log = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "Salem", category: "library")
    /// `--profile <name>` (the Mac's betas, `make run-mac ARGS="--profile beta"`): a library and settings of its own,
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
            guard Self.isDevicesPush(userInfo) else { return .noData }
            syncOtherDevices()
            while let running = devicesSync { await running.value }  // the one asked for after a running send too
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
    #else
        /// Before the first window, as on iOS: its views read the player.
        func applicationDidFinishLaunching(_ notification: Notification) {
            showIcon()
        }

        /// The Dock's icon while Salem runs (the app's own once it quits): the one picked in Appearance (plan D36), and
        /// a profile's name on a red tag over it. Drawn, since the Dock's own badge didn't show.
        func showIcon() {
            let choice = IconChoice.current
            NSApp.applicationIconImage = nil  // the app's own
            if choice != .standard { NSApp.applicationIconImage = Self.icon(choice) }
            guard let profile = Self.profile else { return }
            let icon = NSApp.applicationIconImage ?? NSImage()
            let side = icon.size.height
            let tag = NSAttributedString(
                string: profile.uppercased(),
                attributes: [.font: NSFont.boldSystemFont(ofSize: side * 0.16), .foregroundColor: NSColor.white])
            NSApp.applicationIconImage = NSImage(size: icon.size, flipped: false) { rect in
                icon.draw(in: rect)
                let text = tag.size()
                let capsule = NSRect(
                    x: (rect.width - text.width) / 2 - side * 0.05, y: side * 0.04,
                    width: text.width + side * 0.1, height: text.height + side * 0.02)
                NSColor.systemRed.setFill()
                NSBezierPath(roundedRect: capsule, xRadius: capsule.height / 2, yRadius: capsule.height / 2).fill()
                tag.draw(at: NSPoint(x: capsule.minX + side * 0.05, y: capsule.minY + side * 0.01))
                return true
            }
        }

        /// `choice` as a Mac icon: on macOS's icon grid, a rounded square 824 of 1024 points wide in the middle.
        private static func icon(_ choice: IconChoice) -> NSImage {
            NSImage(size: NSSize(width: 512, height: 512), flipped: false) { rect in
                let square = rect.insetBy(dx: rect.width * 100 / 1024, dy: rect.height * 100 / 1024)
                let radius = square.width * 0.225
                let (top, bottom) = choice.background.gradient
                let colors = [bottom, top].map { NSColor(srgbRed: $0.red, green: $0.green, blue: $0.blue, alpha: 1) }
                NSGradient(starting: colors[0], ending: colors[1])?.draw(
                    in: NSBezierPath(roundedRect: square, xRadius: radius, yRadius: radius), angle: 90)
                let margin = square.width * (1 - IconChoice.artScale) / 2
                NSImage(named: "IconArt/\(choice.art.rawValue)")?.draw(in: square.insetBy(dx: margin, dy: margin))
                return true
            }
        }

        func applicationWillFinishLaunching(_ notification: Notification) {
            launch()
            watchMenuBarIcon()
            NSApplication.shared.registerForRemoteNotifications()  // silent pushes from iCloud
        }

        /// Another device synced through iCloud (plan D31).
        func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
            if Self.isDevicesPush(userInfo as [AnyHashable: Any]) { syncOtherDevices() }
        }

        /// The Mac's scenes stay active while their windows show, so a return to Salem syncs here (plan D31).
        func applicationDidBecomeActive(_ notification: Notification) {
            syncOtherDevices()
        }

        /// Quitting doesn't take the scenes to the background: save the second here (plan D10).
        func applicationWillTerminate(_ notification: Notification) {
            player?.save()
        }

        /// The Dock icon's menu, as Music's: the playback menu.
        func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
            let menu = playbackMenu()
            return menu.items.isEmpty ? nil : menu
        }

        /// The Dock's and the menu bar icon's: the track, then Play or Pause, Next and Previous (`PlaybackMenuItems`
        /// in SwiftUI's context menus). Empty while nothing is loaded.
        private func playbackMenu() -> NSMenu {
            let menu = NSMenu()
            guard let player, let id = player.queue?.current else { return menu }
            if let track = track(id) {
                // No action: shown dimmed, as a heading.
                let title = [track.title ?? String(localized: "Untitled"), track.artist].compactMap(\.self)
                menu.addItem(withTitle: title.joined(separator: " — "), action: nil, keyEquivalent: "")
                menu.addItem(.separator())
            }
            let pauses = player.isPlaying || player.fetching != nil
            add(
                [
                    (pauses ? String(localized: "Pause") : String(localized: "Play"), #selector(playPause)),
                    (String(localized: "Next"), #selector(nextTrack)),
                    (String(localized: "Previous"), #selector(previousTrack)),
                ], to: menu)
            return menu
        }

        private func add(_ items: [(String, Selector)], to menu: NSMenu) {
            for (title, action) in items {
                menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self
            }
        }

        /// A right click, or a Control-click, on the menu bar's icon opens the playback menu and the ways to the
        /// windows; a click opens the mini player (`SalemApp`). `MenuBarExtra` has no menu of its own for that.
        private func watchMenuBarIcon() {
            NSEvent.addLocalMonitorForEvents(matching: [.rightMouseDown, .leftMouseDown]) { event in
                // A local monitor runs on the main thread, with the event.
                nonisolated(unsafe) let event = event
                let handled = MainActor.assumeIsolated {
                    // ponytail: the icon's window is told by AppKit's private class name; were it renamed, a right
                    // click would open the mini player, as a click does.
                    guard event.type == .rightMouseDown || event.modifierFlags.contains(.control),
                        let window = event.window, NSStringFromClass(type(of: window)) == "NSStatusBarWindow",
                        let view = window.contentView, let app = AppDelegate.shared
                    else { return false }
                    let menu = app.playbackMenu()
                    if !menu.items.isEmpty { menu.addItem(.separator()) }
                    app.add(
                        [
                            (String(localized: "Show Main Window"), #selector(AppDelegate.showMainWindow)),
                            (String(localized: "Visualizer in Full Screen"), #selector(AppDelegate.showVisualizer)),
                        ], to: menu)
                    // Under the icon, as its menu would be.
                    menu.popUp(positioning: nil, at: NSPoint(x: 0, y: view.isFlipped ? view.bounds.maxY : 0), in: view)
                    return true
                }
                return handled ? nil : event
            }
        }

        @objc private func playPause() { player?.togglePlayPause() }
        @objc private func nextTrack() { player?.next() }
        @objc private func previousTrack() { player?.previous() }
        @objc private func showMainWindow() { openWindow.map(MacWindow.showMain) }
        @objc private func showVisualizer() { openWindow.map(MacWindow.showVisualizerFullScreen) }
    #endif

    private func launch() {
        Self.shared = self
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
                trackURL: { synthetic ? nil : try? database.blob($0).flatMap { $0.stored ? blobs.url(for: $0) : nil } })
            player.defaultRules = { .appDefaults }
            player.usesReplayGain = { Self.replayGain }
            systemControls = SystemControls(controller: player, database: database, artwork: artwork)
            self.player = player
            Task {
                // Its top folder shows this name: given at every launch, it follows the user's language (plan D28).
                _ = try? await database.documentsSource(named: Self.deviceSourceName)
                hiddenFromAlbums = (try? await database.foldersHiddenFromAlbums()) ?? []
                notDownloaded = (try? await database.notDownloaded()) ?? []
                await reloadPlaylists()
                try? database.moveServersKeptFolders(rules: .appDefaults)  // Sources' toggles, before Downloads
                await reloadKept()
            }
            if !isSynthetic { startSync(scanner, in: library) }
            #if os(macOS)
                route(engine, of: player)
                matchSampleRate(of: player)
            #endif
            player.restore()  // after `startSync`: what plays next depends on what can be downloaded (plan D25)
            sendPlaying(player)
        } catch {
            log.fault("Couldn't open the library: \(error)")
        }
    }

    /// On launch and every return to the foreground: Documents (files may have been copied in meanwhile), and the
    /// servers not synced for 6 hours.
    func syncLibrary() {
        guard let sync else { return }
        Task { await sync.syncAll(olderThan: 6 * 3600) }
    }

    /// Pull to refresh: Documents again, retrying files that failed before, then every server. Returns once Documents
    /// is done: a server's sync can take long, and its progress shows in Sources.
    func refresh() async {
        guard let sync, let sources = try? await sync.library.database.sources() else { return }
        for source in sources where source.kind != .documents {
            Task { await sync.sync(source) }
        }
        if let documents = sources.first(where: { $0.kind == .documents }) {
            await sync.sync(documents, retryingFailures: true)
        }
    }

    /// The folder of Documents where music handed to Salem as a copy (the share sheet, AirDrop) goes: a folder
    /// playlist like any other.
    nonisolated static let receivedFolder = "Received"
    /// Files opened in Salem together, waiting to be handled as one (`open`).
    @ObservationIgnored private var opening: [URL] = []
    /// A file opened in Salem that couldn't be played, and why: `RootView` shows it.
    var openFailure: (name: String, message: String)?

    /// Music opened in Salem (plan D33). A copy iOS hands over (the share sheet, AirDrop) joins the library in
    /// `Received`; a file opened in place (Files, Finder's Open With, the Dock) only plays, outside the library.
    ///
    /// ponytail: the Mac hands over several files one call each; those that arrive within a moment go together and
    /// the first plays. One opened later starts again.
    func open(_ url: URL) {
        opening.append(url)
        guard opening.count == 1 else { return }
        Task {
            try? await Task.sleep(for: .milliseconds(300))
            let urls = opening
            opening = []
            let copies = urls.filter(Self.isInInbox)
            if !copies.isEmpty { await receive(copies) }
            if copies.count < urls.count { await play(opened: urls.filter { !Self.isInInbox($0) }) }
        }
    }

    /// Plays files opened in place without adding them to the library, in place of those opened before.
    private func play(opened urls: [URL]) async {
        guard let scanner else { return }
        do {
            let (sourceID, paths, failures) = try await scanner.open(
                urls, sourceName: String(localized: "Opened Files"))
            if let failure = failures.first {
                openFailure = ((failure.path as NSString).lastPathComponent, message(for: failure.reason))
            }
            guard let first = paths.first, let track = try scanner.database.trackID(sourceID: sourceID, path: first)
            else { return }
            await play(.folder(Folder(sourceID: sourceID, path: "")), startingAt: track, newCycle: true)
        } catch {
            openFailure = (urls[0].lastPathComponent, message(for: error))
        }
    }

    /// Moves copies out of iOS's Inbox into `Received`, scans them and plays the first.
    private func receive(_ urls: [URL]) async {
        guard let sync, let database = scanner?.database, let documents = try? await database.documentsSource(),
            let sourceID = documents.id
        else { return }
        let folder = URL.documentsDirectory.appending(path: Self.receivedFolder)
        var paths: [String] = []
        for url in urls {
            do {
                paths.append(try await Task.detached { try Self.move(url, into: folder) }.value)
            } catch {
                openFailure = (url.lastPathComponent, message(for: error))
            }
        }
        guard !paths.isEmpty else { return }
        // Opening a file brings Salem to the foreground, which scans Documents: joined, that scan may have listed
        // `Received` before the move, so it runs once more if the file isn't there.
        var track: TrackID?
        for _ in 0..<2 where track == nil {
            await sync.sync(documents)
            track = paths.lazy.compactMap { try? database.trackID(sourceID: sourceID, path: $0) }.first
        }
        if let track {
            await play(.folder(Folder(sourceID: sourceID, path: Self.receivedFolder)), startingAt: track)
        } else {
            let failure = try? await scanner?.skippedFiles(of: sourceID).first { $0.path == paths[0] }
            openFailure = (
                (paths[0] as NSString).lastPathComponent,
                failure.map { message(for: $0.reason) } ?? message(for: ImportError.notSupported)
            )
        }
    }

    /// Moves `url` out of the Inbox into `folder` and returns its path in Documents. A file of the same name is kept
    /// if it's the same, so receiving one twice doesn't add it twice; a different one gets a number.
    nonisolated private static func move(_ url: URL, into folder: URL) throws -> String {
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        var destination = folder.appending(path: url.lastPathComponent)
        var number = 1
        while files.fileExists(atPath: destination.path)
            && !files.contentsEqual(atPath: destination.path, andPath: url.path)
        {
            number += 1
            destination = folder.appending(
                path: "\(url.deletingPathExtension().lastPathComponent) \(number).\(url.pathExtension)")
        }
        if files.fileExists(atPath: destination.path) {
            try files.removeItem(at: url)
        } else {
            try files.moveItem(at: url, to: destination)
        }
        return "\(receivedFolder)/\(destination.lastPathComponent)"
    }

    /// Whether `url` is a copy iOS left in Documents' Inbox for Salem (AirDrop, the share sheet): Salem's to delete,
    /// unlike a file opened in place from Files.
    nonisolated static func isInInbox(_ url: URL) -> Bool {
        url.resolvingSymlinksInPath().deletingLastPathComponent().path
            == URL.documentsDirectory.appending(path: LibraryScanner.inbox).resolvingSymlinksInPath().path
    }

    /// Deletes `url` if it's a copy in the Inbox.
    nonisolated static func removeFromInbox(_ url: URL) {
        if isInInbox(url) { try? FileManager.default.removeItem(at: url) }
    }

    /// A server to browse while adding or editing it. Listings only, so on any network, Wi-Fi only or not.
    func browser(_ kind: Source.Kind, url: URL, user: String?, password: String?) throws -> (any RemoteSource)? {
        try downloads.map { try Self.remote(kind, url: url, user: user, password: password, wifiOnly: false, $0) }
    }

    /// A saved server to browse, signed in with its password from the Keychain if it has a user.
    func browser(for source: Source) throws -> (any RemoteSource)? {
        guard let url = source.url else { throw RemoteSourceError.unauthorized }
        return try browser(source.kind, url: url, user: source.user, password: try Self.password(of: source))
    }

    /// The backend for a server of `kind`. A Subsonic server always has a user: without one, it asks to sign in.
    private static func remote(
        _ kind: Source.Kind, url: URL, user: String?, password: String?, wifiOnly: Bool, _ downloads: DownloadSession
    ) throws -> any RemoteSource {
        switch kind {
        case .subsonic:
            guard let user, let password else { throw RemoteSourceError.unauthorized }
            return SubsonicSource(
                root: url, credentials: .password(user: user, password: password), wifiOnly: wifiOnly,
                downloads: downloads)
        case .webdav, .documents, .opened:
            return WebDAVSource(root: url, user: user, password: password, wifiOnly: wifiOnly, downloads: downloads)
        }
    }

    /// A saved server's password from the Keychain; nil for a server without users. Throws `unauthorized` if one with
    /// a user has none stored.
    static func password(of source: Source) throws -> String? {
        guard let url = source.url, let user = source.user else { return nil }
        guard let password = try Keychain().password(for: url, user: user) else {
            throw RemoteSourceError.unauthorized
        }
        return password
    }

    /// Saves a new or changed server, with its password when given (the one stored is kept otherwise; a server without
    /// users has none), and syncs it.
    /// The database first: a password stored for a server that failed to save would stay in the Keychain for good.
    /// One that fails to store leaves the server asking to sign in.
    func save(_ source: Source, password: String?, replacing previous: Source? = nil) async throws {
        guard let sync, let url = source.url else { return }
        let user = source.user
        var source = source
        if source.id == nil {
            source.id = try await sync.library.database.add(source)
        } else {
            try await sync.library.database.update(source)
        }
        if let password, let user { try Keychain().setPassword(password, for: url, user: user) }
        if let old = previous?.url, let oldUser = previous?.user, old != url || oldUser != user {
            if password == nil, let user, let stored = try Keychain().password(for: old, user: oldUser) {
                try Keychain().setPassword(stored, for: url, user: user)
            }
            if await !isPasswordShared(url: old, user: oldUser) {
                try Keychain().deletePassword(for: old, user: oldUser)
            }
        }
        Task { await sync.sync(source, retryingFailures: true) }
    }

    /// Removes a server, its music and its password, unless another server shares it.
    func remove(_ source: Source) async {
        await sync?.remove(source)
        guard let url = source.url, let user = source.user, await !isPasswordShared(url: url, user: user) else {
            return
        }
        try? Keychain().deletePassword(for: url, user: user)
    }

    /// Whether a saved server uses this address and user, and so the one Keychain item for them (plan D8.11). Always,
    /// in a profile: the Keychain is shared with the everyday library, which may use it.
    private func isPasswordShared(url: URL, user: String) async -> Bool {
        guard Self.profile == nil else { return true }
        let sources = (try? await scanner?.database.sources()) ?? []
        return sources.contains { $0.url?.absoluteString == url.absoluteString && $0.user == user }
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
                return try Self.remote(
                    source.kind, url: url, user: source.user, password: try Self.password(of: source),
                    wifiOnly: Self.wifiOnly, downloads)
            }
        }
        let paused = UserDefaults.salem.array(forKey: Self.pausedKey) as? [SourceID] ?? []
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
        sync.onPausedChanged = { UserDefaults.salem.set(Array($0), forKey: Self.pausedKey) }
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
            log.error("Hide from albums: \(error)")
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
            log.error("Playlists shelf: \(error)")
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
            log.error("New playlist: \(error)")
        }
    }

    /// Adds tracks at the end of a custom playlist, but none it already has; if it's playing, its queue takes them.
    func add(_ addition: Addition, to playlist: PlaylistSource) async {
        do {
            try scanner?.database.add(await trackIDs(of: addition), to: playlist)
        } catch {
            log.error("Add to playlist: \(error)")
        }
        await libraryChanged()
    }

    /// A custom playlist's tracks are now `trackIDs`, after a reorder or a removal. Playing, its queue follows: without
    /// shuffle in the new order, on the same track (plan D10 reconcile).
    func setTracks(_ trackIDs: [TrackID], of playlist: PlaylistSource) async {
        do {
            try scanner?.database.setTracks(trackIDs, of: playlist)
        } catch {
            log.error("Edit playlist: \(error)")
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
            guard let database = scanner?.database else { return [] }
            if playable { return await playableTrackIDs(of: source) ?? [] }
            if case .custom = source { return (try? await database.customTrackIDs(of: source)) ?? [] }
            let rules = (try? database.savedPlaylist(for: source))?.rules ?? .appDefaults
            return (try? await database.trackIDs(of: source, includeSubfolders: rules.includeSubfolders)) ?? []
        }
    }

    /// What the playlist of `source` plays now, per its rules (subfolders or not, plan D10), and with Downloaded Only
    /// only what's on this device (plan D35); nil if it's gone.
    func playableTrackIDs(of source: PlaylistSource, _ rules: PlaybackRules? = nil) async -> [TrackID]? {
        guard let database = scanner?.database else { return nil }
        let rules = rules ?? (try? database.savedPlaylist(for: source))?.rules ?? .appDefaults
        return try? await database.trackIDs(of: source, includeSubfolders: rules.includeSubfolders)?.filter(lists)
    }

    /// Whether views list `track`: every one, or with Downloaded Only those on this device (plan D35).
    func lists(_ track: TrackID) -> Bool {
        !downloadedOnly || !notDownloaded.contains(track)
    }

    private func reloadPlaylists() async {
        guard let database = scanner?.database else { return }
        listed = (try? await database.listedSources()) ?? []
        shelfPlaylists = (try? await database.listedPlaylists(downloadedOnly: downloadedOnly)) ?? []
    }

    func renamePlaylist(_ source: PlaylistSource, to name: String) async {
        do {
            try scanner?.database.renamePlaylist(source, to: name)
            libraryRevision += 1  // shelves and its screen show the new name
            await reloadPlaylists()
        } catch {
            log.error("Rename playlist: \(error)")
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
            log.error("Delete playlist: \(error)")
        }
    }

    /// Settings › Sync › Sync Through: the server whose `Salem/devices` folder this device syncs with other devices
    /// through (its shared ID), or none (plan D31). Each device's own choice.
    static let devicesThroughKey = "devices.through"
    /// Sync Through's value for iCloud; any other is a server's shared ID.
    static let iCloud = "icloud"
    /// Whether this launch made sure iCloud has the devices' zone and the subscription for pushes.
    var cloudSubscribed = false
    /// When the last sync with other devices through a server ended, and why the last one failed since.
    var devicesSyncedAt: Date?
    var devicesFailure: String?
    /// The latest sync with other devices that took something: Last Sync opens it. Kept while the app runs.
    var devicesChanges: DevicesChanges?
    /// What an import took, or Last Sync's, showing: in a sheet on iOS, a window on the Mac.
    var shownChanges: DevicesChanges?
    private var devicesSync: Task<Void, Never>?
    /// What was asked for while a sync or send ran (its `sendOnly`): it goes after, so neither the last change here nor
    /// another device's (a push, Sync Now) is left behind. A sync covers a send.
    private var askedAgain: Bool?
    /// Whether a sync with other devices is running, not a send: Sync Now shows it.
    private(set) var isSyncingDevices = false
    var downloadSession: DownloadSession? { downloads }

    /// Syncs with other devices through the server chosen, if any: on launch, on each return to the foreground and on
    /// leaving it, so a change made here waits there for the next device opened. One at a time. `sendOnly` leaves this
    /// device's package without reading the others': what a track change or a pause sends while Now Playing syncs.
    ///
    /// ponytail: not a few seconds after each change, as D31 says; on leaving the app is enough while it's foreground
    /// to foreground. Debounce the library's changes if two devices open at once show stale.
    func syncOtherDevices(sendOnly: Bool = false) {
        guard !isSynthetic else { return }
        guard devicesSync == nil else {
            askedAgain = (askedAgain ?? true) && sendOnly
            return
        }
        let time = BackgroundTime("Devices sync", onExpiry: {})
        isSyncingDevices = !sendOnly
        devicesSync = Task {
            defer {
                time.end()
                (devicesSync, isSyncingDevices) = (nil, false)
                if let sendOnly = askedAgain {
                    askedAgain = nil
                    syncOtherDevices(sendOnly: sendOnly)
                }
            }
            do {
                guard let place = try await devicesServer(), let database = scanner?.database else { return }
                if sendOnly {
                    try await database.send(
                        through: place, preferences: sharedPreferences, now: .now, kinds: SharedKind.synced)
                    (devicesSyncedAt, devicesFailure) = (.now, nil)
                    return
                }
                let changes = try await database.sync(
                    through: place, preferences: sharedPreferences, now: .now, kinds: SharedKind.synced)
                await take(changes)
                (devicesSyncedAt, devicesFailure) = (.now, nil)
                if !changes.summary.isEmpty { devicesChanges = DevicesChanges(summary: changes.summary, date: .now) }
            } catch {
                devicesFailure = message(for: error)
                log.error("Devices sync: \(error)")
            }
        }
    }

    /// Sends what plays to other devices at each track change and pause, while Now Playing syncs (plan D31): the
    /// next device opened carries on from there.
    private func sendPlaying(_ player: PlaybackController) {
        Task { [weak self] in
            var last: (track: TrackID?, playing: Bool)?
            for await (track, playing) in Observations({ (player.queue?.current, player.isPlaying) }) {
                defer { last = (track, playing) }
                guard let last, track != last.track || last.playing && !playing,
                    SharedKind.synced.contains(.playback)
                else { continue }
                self?.syncOtherDevices(sendOnly: true)
            }
        }
    }

    /// Another device's changes came in (plan D31): servers it removed go with their music, those it added or changed
    /// sync, views reload, and the playing playlist follows its new rules.
    func otherDevicesChanged(_ changes: LibraryDatabase.SharedChanges) async {
        guard let database = scanner?.database else { return }
        for id in changes.removedSources {
            if let source = try? await database.source(id) { await remove(source) }
        }
        for id in changes.changedSources {
            if let source = try? await database.source(id) { Task { await sync?.sync(source) } }
        }
        hiddenFromAlbums = (try? await database.foldersHiddenFromAlbums()) ?? hiddenFromAlbums
        await reloadPlaylists()
        if let player, let playlist = player.playlist,
            let rules = (try? database.savedPlaylist(for: playlist.source))?.rules, rules != playlist.rules
        {
            player.setRules(rules)
        }
        rulesRevision += 1
        await libraryChanged()
    }

    /// Views reload, and the queue playing follows its folder or album.
    private func libraryChanged() async {
        notDownloaded = (try? await scanner?.database.notDownloaded()) ?? notDownloaded
        await reloadPlaylists()  // a folder no longer synced leaves the sidebar
        await reloadKept()
        libraryRevision += 1
        if let playlist = player?.playlist {
            await reconcilePlayer(with: playlist.source, playlist.rules)
        }
    }

    /// The period Most Played shows, as last picked (plan D23, D15); the shelf and CarPlay show it too.
    static let mostPlayedPeriodKey = "mostPlayed.period"
    static var mostPlayedPeriod: PlayPeriod {
        UserDefaults.salem.string(forKey: mostPlayedPeriodKey).flatMap(PlayPeriod.init) ?? .month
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

    /// The servers paused in Sources, kept between launches (plan D15).
    private static let pausedKey = "sync.paused"

    /// "Wi-Fi only" in Settings (plan D8.7, D15), on unless turned off.
    static let wifiOnlyKey = "sync.wifiOnly"
    static var wifiOnly: Bool { UserDefaults.salem.object(forKey: wifiOnlyKey) as? Bool ?? true }

    /// "Cache Size" in Settings, in GB (plan D25, D15).
    static let cacheSizeKey = "sync.cacheGB"
    static let cacheSizes = [1, 5, 10, 25, 50]
    static var cacheLimit: Int64 {
        Int64(UserDefaults.salem.object(forKey: cacheSizeKey) as? Int ?? 10) * 1_000_000_000
    }

    #if os(macOS)
        /// "Match Sample Rate" in Settings › Playback (plan D30), on unless turned off.
        static let matchSampleRateKey = "playback.matchSampleRate"
        static var matchesSampleRate: Bool {
            UserDefaults.salem.object(forKey: matchSampleRateKey) as? Bool ?? true
        }

        static let outputDeviceKey = "playback.outputDevice"

        /// Sends the music to `outputRoute`, again whenever the device picked changes, is unplugged or returns, and at
        /// each play or pause: the engine moves to the system's output by itself when its device fails mid-track, and a
        /// device that stays listed gets the music back at the next Play.
        private func route(_ engine: AVQueuePlayerEngine, of player: PlaybackController) {
            Task { [weak self] in
                for await (device, _) in Observations({ (self?.outputRoute?.id, player.isPlaying) })
                where engine.outputDevice != device {
                    engine.outputDevice = device
                }
            }
        }

        /// Sets the output device (`outputRoute`) to each track's rate as it starts playing (plan D30), or as the music
        /// moves to another device: not while paused, so opening Salem doesn't change the rate under another app's
        /// music. The device stays at the last rate after quitting, as the system leaves it.
        private func matchSampleRate(of player: PlaybackController) {
            Task { [weak self] in
                var matched: (TrackID, String?)?
                for await (id, playing, device) in Observations({
                    (player.queue?.current, player.isPlaying, self?.outputRoute)
                }) {
                    guard playing, let id, matched.map({ $0 != (id, device?.id) }) ?? true, Self.matchesSampleRate,
                        let rate = self?.track(id)?.format?.sampleRate
                    else { continue }
                    matched = (id, device?.id)
                    OutputSampleRate.match(Double(rate), on: device)
                }
            }
        }
    #endif

    /// "ReplayGain" in Settings (plan D12, D15), on unless turned off.
    static let replayGainKey = "playback.replayGain"
    static var replayGain: Bool { UserDefaults.salem.object(forKey: replayGainKey) as? Bool ?? true }

    /// Plays the playlist of `source` with what it holds now, per its rules (subfolders or not, plan D10): from
    /// `track`, or where its `onReturn` rule says.
    func play(_ source: PlaylistSource, startingAt track: TrackID? = nil, newCycle: Bool = false) async {
        guard let player else { return }
        let trackIDs = await trackIDs(of: .playlist(source), playable: true)
        guard !trackIDs.isEmpty else { return }
        player.play(trackIDs, in: source, startingAt: track, newCycle: newCycle)
        await reloadPlaylists()  // "Add to Playlist" lists the latest played first
    }

    /// The Shuffle button: turns the playlist's shuffle rule on and starts a new cycle, reshuffled (plan D10).
    func shuffle(_ source: PlaylistSource) async {
        var rules = (try? scanner?.database.savedPlaylist(for: source))?.rules ?? .appDefaults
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
        } else if let folder = try? await scanner?.database.folder(of: track.blobID) {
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
        guard let database = scanner?.database, let playlist = try? database.savedPlaylist(for: source),
            playlist.rules.onReturn == .resume, let id = playlist.id
        else { return false }
        return (try? database.hasSavedQueue(id)) ?? false
    }

    /// The queue a playlist screen lists its tracks by: the shuffled cycle that plays next, so the list shows the real
    /// order. Live while `source` plays; else `saved` (from `savedShuffledQueue`). Nil: natural order.
    func shownQueue(of source: PlaylistSource, saved: QueueState?) -> QueueState? {
        guard let player, player.playlist?.source == source else { return saved }
        return player.rules.shuffle ? player.queue : nil
    }

    /// The saved queue of `source` if it's shuffled and comes back as it was: `LibraryDatabase.savedShuffledQueue`.
    func savedShuffledQueue(of source: PlaylistSource) async -> QueueState? {
        try? await scanner?.database.savedShuffledQueue(of: source)
    }

    func track(_ id: TrackID) -> Track? {
        try? scanner?.database.track(id)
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

#if os(iOS)
    /// UIKit background time for one sync job: asked for as it starts, given back as it ends or when the time runs
    /// out (`onExpiry` first: it cancels the job).
    @MainActor
    private final class BackgroundTime {
        private var id = UIBackgroundTaskIdentifier.invalid

        init(_ name: String, onExpiry: @escaping () -> Void) {
            id = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
                onExpiry()
                self?.end()
            }
        }

        func end() {
            guard id != .invalid else { return }
            UIApplication.shared.endBackgroundTask(id)
            id = .invalid
        }
    }
#else
    /// A Mac app isn't suspended, but App Nap would slow a sync in a hidden window: the job holds an activity until it
    /// ends. Never expires, so `onExpiry` is unused.
    @MainActor
    private final class BackgroundTime {
        private var activity: (any NSObjectProtocol)?

        init(_ name: String, onExpiry: @escaping () -> Void) {
            activity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep, reason: name)
        }

        func end() {
            activity.map(ProcessInfo.processInfo.endActivity)
            activity = nil
        }
    }
#endif

/// What an "Add to Playlist" menu adds: some tracks, or all of a folder's or an album's.
enum Addition: Hashable {
    case tracks([TrackID])
    case playlist(PlaylistSource)
}

extension UserDefaults {
    /// Salem's settings: a profile's own (`AppDelegate.profile`), else the app's. Views get it through
    /// `.defaultAppStorage`, scenes and commands through `@AppStorage(store:)`.
    nonisolated(unsafe) static let salem =  // UserDefaults is thread-safe, not marked Sendable
        AppDelegate.profile.flatMap { UserDefaults(suiteName: "\(Bundle.main.bundleIdentifier ?? "salem").\($0)") }
        ?? .standard
}
