import Foundation
import Observation
import SalemCore
import SalemLibrary
import SalemSync

/// Handles audio files opened in Salem (plan D33): copies handed over via the share sheet or AirDrop join `Received`,
/// while files opened in place play outside the library.
@MainActor @Observable
final class FileOpener {
    /// The folder of Documents where music handed to Salem as a copy (the share sheet, AirDrop) goes: a folder
    /// playlist like any other.
    nonisolated static let receivedFolder = "Received"

    /// A file opened in Salem that couldn't be played, and why: `RootView` shows it.
    var failure: (name: String, message: String)?

    /// Files opened in Salem together, waiting to be handled as one (`open`).
    @ObservationIgnored private var opening: [URL] = []
    @ObservationIgnored private var scanner: () -> LibraryScanner? = { nil }
    @ObservationIgnored private var sync: () -> SyncCenter? = { nil }
    @ObservationIgnored private var play: (PlaylistSource, TrackID?, Bool) async -> Void = { _, _, _ in }

    func configure(
        scanner: @escaping () -> LibraryScanner?,
        sync: @escaping () -> SyncCenter?,
        play: @escaping (PlaylistSource, TrackID?, Bool) async -> Void
    ) {
        self.scanner = scanner
        self.sync = sync
        self.play = play
    }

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

    /// Plays files opened in place without adding them to the library, in place of those opened before.
    private func play(opened urls: [URL]) async {
        guard let scanner = scanner() else { return }
        do {
            let (sourceID, paths, failures) = try await scanner.open(
                urls, sourceName: String(localized: "Opened Files"))
            if let firstFailure = failures.first {
                failure = ((firstFailure.path as NSString).lastPathComponent, message(for: firstFailure.reason))
            }
            guard let first = paths.first, let track = try scanner.database.trackID(sourceID: sourceID, path: first)
            else { return }
            await play(.folder(Folder(sourceID: sourceID, path: "")), track, true)
        } catch {
            failure = (urls[0].lastPathComponent, message(for: error))
        }
    }

    /// Moves copies out of iOS's Inbox into `Received`, scans them and plays the first.
    private func receive(_ urls: [URL]) async {
        guard let sync = sync(), let database = scanner()?.database,
            let documents = try? await database.documentsSource(),
            let sourceID = documents.id
        else { return }
        let folder = URL.documentsDirectory.appending(path: Self.receivedFolder)
        var paths: [String] = []
        for url in urls {
            do {
                paths.append(try await Task.detached { try Self.move(url, into: folder) }.value)
            } catch {
                failure = (url.lastPathComponent, message(for: error))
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
            await play(.folder(Folder(sourceID: sourceID, path: Self.receivedFolder)), track, false)
        } else {
            let skipped = try? await scanner()?.skippedFiles(of: sourceID).first { $0.path == paths[0] }
            failure = (
                (paths[0] as NSString).lastPathComponent,
                skipped.map { message(for: $0.reason) } ?? message(for: ImportError.notSupported)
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
}
