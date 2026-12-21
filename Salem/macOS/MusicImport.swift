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
        guard let sync, let documents = await read("Import documents source", { try await $0.documentsSource() }),
            let sourceID = documents.id
        else { return MusicImportIssues() }
        let known = await read("Import known entries") { try await $0.syncEntries(of: sourceID) }?.map(\.path) ?? []
        var (playlists, issues) = await Self.place(urls, in: URL.documentsDirectory, moving: moving, known: known)
        // Twice: a scan already running, which this one joins, may have listed Documents before the files arrived.
        await sync.sync(documents)
        await sync.sync(documents)

        guard !playlists.isEmpty,
            let entries = await read("Import entries", { try await $0.syncEntries(of: sourceID) })
        else { return issues }
        // By the Unicode form the paths were built in here, whatever the scan read from the file system.
        let blobs = Dictionary(entries.map { ($0.path.precomposedStringWithCanonicalMapping, $0.blobID) }) { a, _ in a }
        for (name, paths) in playlists {
            let found = paths.compactMap { $0.flatMap { blobs[$0.precomposedStringWithCanonicalMapping] } }
            var ids: [TrackID] = []
            for id in found where !ids.contains(id) { ids.append(id) }  // a song is in a playlist once (D20)
            if !ids.isEmpty { await createPlaylist(named: name, adding: .tracks(ids)) }
            if paths.count > found.count { issues.notFound.append((name, paths.count - found.count)) }
        }
        return issues
    }

    /// Copies or moves each of `urls` (a file or a folder) into `documents`. Returns the playlist files among them, read
    /// before the move (a playlist file on its own is only read, as there's nothing in it to play), each entry as the
    /// path in Documents it names, or nil:
    /// 1. what was imported with it, where it went;
    /// 2. else what's already in Documents (`known`) under the same folder and name;
    /// 3. else the file where it points, if Salem may read it there (Music and Downloads, D34), copied (it may be
    ///    Music's) into a folder named after the playlist;
    /// 4. else the one song in Documents with its name.
    /// Off the main actor: a copy can be long.
    @concurrent nonisolated private static func place(
        _ urls: [URL], in documents: URL, moving: Bool, known: [String]
    ) async -> (playlists: [(name: String, paths: [String?])], issues: MusicImportIssues) {
        let files = FileManager.default
        var playlists: [(name: String, entries: [String], folder: URL)] = []
        var issues = MusicImportIssues()
        var placed: [(from: String, to: URL)] = []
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
                try put(url, in: documents, moving: moving, placed: &placed)
            } catch {
                issues.failed.append((url.lastPathComponent, error.localizedDescription))
            }
        }
        let root = documents.standardizedFileURL.path + "/"
        func inDocuments(_ url: URL) -> String? {
            let path = url.standardizedFileURL.path
            return path.hasPrefix(root) ? String(path.dropFirst(root.count)) : nil
        }
        func whereItWent(_ file: String) -> String? {
            guard let (from, to) = placed.first(where: { file == $0.from || file.hasPrefix($0.from + "/") }) else {
                return nil
            }
            return inDocuments(to).map { $0 + file.dropFirst(from.count) }
        }
        let resolved = playlists.map { playlist in
            let sameFolder = M3U.match(playlist.entries, among: known, minimum: 2)
            let sameName = M3U.match(playlist.entries, among: known)
            let paths = playlist.entries.indices.map { index -> String? in
                let entry = playlist.entries[index]
                let file = (entry.hasPrefix("/") ? URL(filePath: entry) : playlist.folder.appending(path: entry))
                    .standardizedFileURL
                if let path = whereItWent(file.path) ?? sameFolder[index] { return path }
                if audioFileExtensions.contains(file.pathExtension.lowercased()),
                    files.isReadableFile(atPath: file.path)
                {
                    do {
                        try put(file, in: documents.appending(path: playlist.name), moving: false, placed: &placed)
                        return whereItWent(file.path)
                    } catch {
                        issues.failed.append((file.lastPathComponent, error.localizedDescription))
                    }
                }
                return sameName[index]
            }
            return (playlist.name, paths)
        }
        return (resolved, issues)
    }

    /// Copies or moves `url` into `folder`, adding to `placed` where it went. A file already there unchanged stays as
    /// it is; a folder already there takes in what this one holds; another one by the same name is numbered.
    nonisolated private static func put(
        _ url: URL, in folder: URL, moving: Bool, placed: inout [(from: String, to: URL)]
    ) throws {
        let files = FileManager.default
        let from = url.standardizedFileURL.path  // before a move: standardized, a path that's gone reads differently
        func isFolder(_ url: URL) -> Bool { (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        var destination = folder.appending(path: url.lastPathComponent)
        if isFolder(url), isFolder(destination) {
            for item in try files.contentsOfDirectory(at: url, includingPropertiesForKeys: nil) {
                try put(item, in: destination, moving: moving, placed: &placed)
            }
            // Moved out, it's left empty; anything it still holds (a file already in Documents) stays.
            if moving, (try? files.contentsOfDirectory(atPath: url.path))?.isEmpty == true {
                try? files.removeItem(at: url)
            }
            return
        }
        var number = 1
        while files.fileExists(atPath: destination.path) {
            if files.contentsEqual(atPath: destination.path, andPath: url.path) { break }  // the same, already here
            number += 1
            // A folder's whole name: "Mr. Bungle" has no extension.
            let (name, ext) =
                isFolder(url)
                ? (url.lastPathComponent, "") : (url.deletingPathExtension().lastPathComponent, url.pathExtension)
            destination = folder.appending(path: ext.isEmpty ? "\(name) \(number)" : "\(name) \(number).\(ext)")
        }
        if !files.fileExists(atPath: destination.path) {
            // A copy on the same APFS volume is a clone: it takes no space until one of them is edited.
            try moving ? files.moveItem(at: url, to: destination) : files.copyItem(at: url, to: destination)
        }
        placed.append((from, destination))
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
