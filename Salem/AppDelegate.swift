import OSLog
import Observation
import SalemCore
import SalemLibrary
import SalemPlayback
import UIKit

/// Process-level composition root (plan D5).
///
/// iOS can launch Salem with only the CarPlay scene and never create the phone UI scene,
/// so shared state (library, playlists, queue, player) is created and restored here, not in a scene.
/// Views reach it through the environment (`SalemApp`).
@Observable
final class AppDelegate: NSObject, UIApplicationDelegate {
    /// Goes up after every scan, so views reload what they show from the library.
    private(set) var libraryRevision = 0
    /// Goes up after a playlist's rules change, so its screen updates Play / Resume.
    private(set) var rulesRevision = 0
    /// Nil only if the library couldn't be opened at launch (logged).
    @ObservationIgnored private(set) var scanner: LibraryScanner?
    /// Nil like `scanner`. Restored at launch, paused where it was left (plan D10). Observable itself.
    @ObservationIgnored private(set) var player: PlaybackController?
    @ObservationIgnored private var systemControls: SystemControls?
    @ObservationIgnored private var scan: Task<Void, Never>?
    /// Keeps the app running while a scan finishes after it goes to the background. Suspended mid-import, the files
    /// in flight would look like they stopped the app, and the one retried alone could be skipped for good.
    @ObservationIgnored private var scanInBackground = UIBackgroundTaskIdentifier.invalid
    @ObservationIgnored private let log = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "Salem", category: "library")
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

    func application(
        _ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        do {
            // Application Support/Library: library.sqlite, blobs/ (the audio) and artwork/.
            let library = URL.applicationSupportDirectory.appending(path: isSynthetic ? "Library-synthetic" : "Library")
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
            scanner = LibraryScanner(database: database, blobs: blobs, artwork: artwork)
            // Made-up tracks have no file: playing them would fail and skip through the whole queue, saving it and
            // counting a play at every skip. With no URL, Play does nothing.
            let synthetic = isSynthetic
            let player = PlaybackController(
                engine: AVQueuePlayerEngine(), database: database,
                trackURL: { synthetic ? nil : try? database.blob($0).map(blobs.url(for:)) })
            player.defaultRules = { .appDefaults }
            systemControls = SystemControls(controller: player, database: database, artwork: artwork)
            player.restore()
            self.player = player
        } catch {
            log.fault("Couldn't open the library: \(error)")
        }
        return true
    }

    /// Brings the library in line with Documents (files copied in with Finder or the Files app).
    /// A scan already running is left to finish: it will pick up what changed only on the next call.
    /// Files that failed before are skipped until they change, unless `retryingFailures`.
    func scanDocuments(retryingFailures: Bool = false) {
        guard let scanner, scan == nil, !isSynthetic else { return }
        // Utility: it runs on every return to the foreground, and the music playing matters more.
        scanInBackground = UIApplication.shared.beginBackgroundTask(withName: "Library scan") { [weak self] in
            self?.endScanInBackground()  // out of time: the files in flight are retried on the next scan
        }
        scan = Task(priority: .utility) {
            defer {
                scan = nil
                endScanInBackground()
            }
            do {
                let report = try await scanner.scan(.documentsDirectory, retryingFailures: retryingFailures)
                // Views reload, and the queue playing follows its folder or album, only when something changed.
                if report.added + report.removed > 0 {
                    libraryRevision += 1
                    if let playlist = player?.playlist {
                        await reconcilePlayer(with: playlist.source, playlist.rules)
                    }
                }
                log.info(
                    "Scan: \(report.added) added, \(report.unchanged) unchanged, \(report.removed) removed, \(report.failures.count) failed, listing complete: \(report.listingComplete)"
                )
                for failure in report.failures {
                    log.error("Couldn't import \(failure.path): \(failure.reason)")
                }
            } catch {
                log.error("Scan failed: \(error)")
            }
        }
    }

    /// Scans now (or joins the scan running) and returns when it's done: pull to refresh.
    func refresh() async {
        await scan?.value  // a scan already running doesn't retry failures: let it finish, then scan again
        scanDocuments(retryingFailures: true)  // asked for: a file that failed gets another chance
        await scan?.value
    }

    private func endScanInBackground() {
        guard scanInBackground != .invalid else { return }
        UIApplication.shared.endBackgroundTask(scanInBackground)
        scanInBackground = .invalid
    }

    /// Plays the playlist of `source` with what it holds now, per its rules (subfolders or not, plan D10): from
    /// `track`, or where its `onReturn` rule says.
    func play(_ source: PlaylistSource, startingAt track: TrackID? = nil, newCycle: Bool = false) async {
        guard let player, let database = scanner?.database else { return }
        let rules = (try? database.savedPlaylist(for: source))?.rules ?? .appDefaults
        guard let trackIDs = try? await database.trackIDs(of: source, includeSubfolders: rules.includeSubfolders),
            !trackIDs.isEmpty
        else { return }
        player.play(trackIDs, in: source, startingAt: track, newCycle: newCycle)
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
            await play(.folder(path: folder), startingAt: track.blobID)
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
        guard let player, player.playlist?.source == source,
            let trackIDs = try? await scanner?.database.trackIDs(of: source, includeSubfolders: rules.includeSubfolders)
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
