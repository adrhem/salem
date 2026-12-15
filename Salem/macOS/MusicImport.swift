import SalemCore
import SalemLibrary
import SwiftUI
import UniformTypeIdentifiers

/// Music dragged onto the Mac's window, or chosen in File › Import Music…: copied or moved into Documents in its
/// folders, which become folder playlists; an `.m3u` or `.m3u8` among it becomes a custom playlist of the music in
/// Documents it lists.
extension AppDelegate {
    /// What didn't go in: files or folders that couldn't be copied or moved, and the songs each playlist file lists
    /// that aren't in Documents.
    struct MusicImportIssues: Sendable {
        var failed: [(name: String, reason: String)] = []
        var notFound: [(playlist: String, songs: Int)] = []
        var isEmpty: Bool { failed.isEmpty && notFound.isEmpty }
    }

    func importMusic(_ urls: [URL], moving: Bool) async -> MusicImportIssues {
        guard let sync, let database = scanner?.database, let documents = try? await database.documentsSource(),
            let sourceID = documents.id
        else { return MusicImportIssues() }
        let known = (try? await database.syncEntries(of: sourceID))?.map(\.path) ?? []
        var (playlists, issues) = await Self.place(urls, in: URL.documentsDirectory, moving: moving, known: known)
        // Twice: a scan already running, which this one joins, may have listed Documents before the files arrived.
        await sync.sync(documents)
        await sync.sync(documents)

        guard !playlists.isEmpty, let entries = try? await database.syncEntries(of: sourceID) else { return issues }
        let blobs = Dictionary(entries.map { ($0.path, $0.blobID) }) { first, _ in first }
        for (name, listed) in playlists {
            var ids: [TrackID] = []
            for path in M3U.match(listed, among: Array(blobs.keys)) {
                if let id = path.flatMap({ blobs[$0] }), !ids.contains(id) { ids.append(id) }
            }
            if !ids.isEmpty { await createPlaylist(named: name, adding: .tracks(ids)) }
            let missing = listed.count - ids.count
            if missing > 0 { issues.notFound.append((name, missing)) }
        }
        return issues
    }

    /// Copies or moves each of `urls` (a file or a folder) into `documents`. Returns the playlist files among them, read
    /// before the move: a playlist file on its own is only read, as there's nothing in it to play. What a playlist lists
    /// that's neither in Documents (`known`) nor among `urls` comes from where it points, if Salem may read it there
    /// (Music and Downloads, D34), into a folder named after the playlist: always copied, as it may be Music's.
    /// Off the main actor: a copy can be long.
    @concurrent nonisolated private static func place(
        _ urls: [URL], in documents: URL, moving: Bool, known: [String]
    ) async -> (playlists: [(name: String, entries: [String])], issues: MusicImportIssues) {
        let files = FileManager.default
        var playlists: [(name: String, entries: [String], folder: URL)] = []
        var issues = MusicImportIssues()
        for url in urls {
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            let tree = files.enumerator(at: url, includingPropertiesForKeys: nil)?.compactMap { $0 as? URL } ?? []
            for file in [url] + tree where M3U.fileExtensions.contains(file.pathExtension.lowercased()) {
                if let data = try? Data(contentsOf: file) {
                    playlists.append(
                        (
                            file.deletingPathExtension().lastPathComponent, M3U.entries(in: data),
                            file.deletingLastPathComponent()
                        ))
                }
            }
            if M3U.fileExtensions.contains(url.pathExtension.lowercased()) { continue }
            do {
                try put(url, in: documents, moving: moving)
            } catch {
                issues.failed.append((url.lastPathComponent, error.localizedDescription))
            }
        }
        let dropped = urls.map(\.standardizedFileURL.path)
        for playlist in playlists {
            for (entry, match) in zip(playlist.entries, M3U.match(playlist.entries, among: known)) where match == nil {
                let file = (entry.hasPrefix("/") ? URL(filePath: entry) : playlist.folder.appending(path: entry))
                    .standardizedFileURL
                guard audioFileExtensions.contains(file.pathExtension.lowercased()),
                    files.isReadableFile(atPath: file.path),
                    !dropped.contains(where: { file.path == $0 || file.path.hasPrefix($0 + "/") })
                else { continue }
                do {
                    try put(file, in: documents.appending(path: playlist.name), moving: false)
                } catch {
                    issues.failed.append((file.lastPathComponent, error.localizedDescription))
                }
            }
        }
        return (playlists.map { ($0.name, $0.entries) }, issues)
    }

    /// Copies or moves `url` into `folder`, numbered if its name is taken there; a file already there unchanged stays
    /// as it is.
    nonisolated private static func put(_ url: URL, in folder: URL, moving: Bool) throws {
        let files = FileManager.default
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        var destination = folder.appending(path: url.lastPathComponent)
        var number = 1
        while files.fileExists(atPath: destination.path) {
            if files.contentsEqual(atPath: destination.path, andPath: url.path) { return }  // the same, already here
            number += 1
            let name = url.deletingPathExtension().lastPathComponent
            destination = folder.appending(
                path: url.pathExtension.isEmpty ? "\(name) \(number)" : "\(name) \(number).\(url.pathExtension)")
        }
        // A copy on the same APFS volume is a clone: it takes no space until one of them is edited.
        try moving ? files.moveItem(at: url, to: destination) : files.copyItem(at: url, to: destination)
    }
}

/// Where music is dropped or chosen to import into Documents: asks whether to copy or move it, then says what didn't
/// go in.
struct ImportsMusic: ViewModifier {
    @Environment(Navigation.self) private var navigation
    @State private var pending: [URL] = []
    @State private var issues: AppDelegate.MusicImportIssues?
    private var app: AppDelegate { .shared }

    func body(content: Content) -> some View {
        content
            .dropDestination(for: URL.self) { urls, _ in
                pending = urls.filter(\.isFileURL)
                return !pending.isEmpty
            }
            .fileImporter(
                isPresented: Bindable(navigation).choosingMusic,
                allowedContentTypes: [.audio, .folder, .m3uPlaylist]
                    + [UTType(filenameExtension: "m3u8")].compactMap(\.self),
                allowsMultipleSelection: true
            ) { result in
                pending = (try? result.get()) ?? []
            }
            .confirmationDialog(
                pending.count == 1
                    ? "Import \u{201C}\(pending[0].lastPathComponent)\u{201D}?" : "Import \(pending.count) Items?",
                isPresented: Binding {
                    !pending.isEmpty
                } set: {
                    if !$0 { pending = [] }
                },
                titleVisibility: .visible, presenting: pending
            ) { urls in
                Button("Copy") { start(urls, moving: false) }
                Button("Move") { start(urls, moving: true) }
                Button("Cancel", role: .cancel) {}
            } message: { _ in
                Text("Copying keeps the originals and may double the space your music takes.")
            }
            .alert(
                "Couldn\u{2019}t Import Everything",
                isPresented: Binding {
                    issues != nil
                } set: {
                    if !$0 { issues = nil }
                },
                presenting: issues
            ) { _ in
            } message: { issues in
                Text(
                    (issues.failed.map { "\($0.name): \($0.reason)" }
                        + issues.notFound.map {
                            String(localized: "\u{201C}\($0.playlist)\u{201D}: \($0.songs) songs not found")
                        })
                        .joined(separator: "\n"))
            }
    }

    private func start(_ urls: [URL], moving: Bool) {
        Task {
            let found = await app.importMusic(urls, moving: moving)
            if !found.isEmpty { issues = found }
        }
    }
}
