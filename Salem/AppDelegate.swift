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
    /// Nil only if the library couldn't be opened at launch (logged).
    @ObservationIgnored private(set) var scanner: LibraryScanner?
    /// Nil like `scanner`. Restored at launch, paused where it was left (plan D10). Observable itself.
    @ObservationIgnored private(set) var player: PlaybackController?
    @ObservationIgnored private var systemControls: SystemControls?
    @ObservationIgnored private var scan: Task<Void, Never>?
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
            if isSynthetic { try database.fillSynthetic() }  // first launch only: a filled one is left as it is
            let blobs = BlobStore(directory: library.appending(path: "blobs"))
            let artwork = ArtworkStore(directory: library.appending(path: "artwork"))
            scanner = LibraryScanner(database: database, blobs: blobs, artwork: artwork)
            let player = PlaybackController(
                engine: AVQueuePlayerEngine(), database: database,
                trackURL: { try? database.blob($0).map(blobs.url(for:)) })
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
        scan = Task(priority: .utility) {
            defer { scan = nil }
            do {
                let report = try await scanner.scan(.documentsDirectory, retryingFailures: retryingFailures)
                // Views reload, and the queue playing follows its folder or album, only when something changed.
                if report.added + report.removed > 0 {
                    libraryRevision += 1
                    if let player, let source = player.playlist?.source,
                        let trackIDs = try await scanner.database.trackIDs(of: source)
                    {
                        player.reconcile(with: trackIDs)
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
        scanDocuments(retryingFailures: true)  // asked for: a file that failed gets another chance
        await scan?.value
    }

    func track(_ id: TrackID) -> Track? {
        try? scanner?.database.track(id)
    }

    /// The 1,500 px cover, or the 600 px one for lists and the mini player (plan D16).
    func coverURL(of track: Track, thumbnail: Bool = false) -> URL? {
        guard let id = track.artworkID, let artwork = scanner?.artwork else { return nil }
        return thumbnail ? artwork.thumbnailURL(for: id) : artwork.url(for: id)
    }
}
