import OSLog
import SalemLibrary
import SalemPlayback
import UIKit

/// Process-level composition root (plan D5).
///
/// iOS can launch Salem with only the CarPlay scene and never create the phone UI scene,
/// so shared state (library, playlists, queue, player) is created and restored here, not in a scene.
final class AppDelegate: NSObject, UIApplicationDelegate {
    private let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Salem", category: "library")
    /// Nil only if the library couldn't be opened at launch (logged).
    private(set) var scanner: LibraryScanner?
    /// Nil like `scanner`. Restored at launch, paused where it was left (plan D10).
    private(set) var player: PlaybackController?
    private var systemControls: SystemControls?
    private var scan: Task<Void, Never>?

    func application(
        _ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        do {
            // Application Support/Library: library.sqlite, blobs/ (the audio) and artwork/.
            let library = URL.applicationSupportDirectory.appending(path: "Library")
            try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
            // Music doesn't belong in iCloud backups: it would eat the user's quota (plan D8).
            for var url in [library, URL.documentsDirectory] {
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try url.setResourceValues(values)
            }
            let database = try LibraryDatabase.open(at: library.appending(path: "library.sqlite"))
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
    func scanDocuments() {
        guard let scanner, scan == nil else { return }
        scan = Task {
            defer { scan = nil }
            do {
                let report = try await scanner.scan(.documentsDirectory)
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
}
