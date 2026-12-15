import OSLog
import SalemCore
import SalemLibrary
import SalemSync
import SwiftUI

/// Keep Downloaded from the library (plan D25): a folder of a server, an album or a custom playlist kept downloaded on
/// this device, besides the folders each server keeps in Sources.
extension AppDelegate {
    func reloadKept() async {
        guard let database = scanner?.database else { return }
        kept = (try? await database.keptSources()) ?? kept
        keptByFolder = (try? await database.keptByFolder()) ?? keptByFolder
        let servers = (try? await database.sources().filter { $0.kind != .documents }) ?? []
        serversKeptFolders = Dictionary(servers.compactMap { s in s.id.map { ($0, s.keptFolders) } }) { a, _ in a }
    }

    /// Whether `source` can be kept downloaded: a folder of a server, an album or a custom playlist.
    func canKeep(_ source: PlaylistSource) -> Bool {
        switch source {
        case .folder(let sourceID, _): serversKeptFolders[sourceID] != nil
        case .album, .custom: true
        case .mostPlayed: false
        }
    }

    /// Whether `source` is a folder inside one kept downloaded, by its server or from the library, or an album or
    /// custom playlist all inside such folders: kept with them.
    func isKeptByFolder(_ source: PlaylistSource) -> Bool {
        guard case .folder(let sourceID, let path) = source else { return keptByFolder.contains(source) }
        let fromLibrary = kept.compactMap { kept -> RemotePath? in
            guard case .folder(sourceID, let folder) = kept, folder != path else { return nil }
            return folder
        }
        return FolderChoice((serversKeptFolders[sourceID] ?? []) + fromLibrary).covers(path)
    }

    /// Keeps `source` downloaded, or stops: its files then stay, as the cache's. Kept, its servers sync at once.
    func setKept(_ source: PlaylistSource, _ on: Bool) async {
        guard let database = scanner?.database else { return }
        do {
            try database.setKept(on, source, rules: .appDefaults)
            await reloadKept()
            guard on else { return }
            for id in try await database.downloads(of: source).servers {
                if let server = try await database.source(id) { Task { await sync?.sync(server) } }
            }
        } catch {
            Logger(subsystem: Bundle.main.bundleIdentifier ?? "Salem", category: "app").error(
                "Keep Downloaded: \(error)")
        }
    }
}

/// "Keep Downloaded" in a playlist's menus, or a folder's row in Downloads; checked and dimmed inside a folder kept
/// downloaded.
struct KeepDownloadedToggle<Title: View>: View {
    let source: PlaylistSource
    @ViewBuilder var title: Title
    private var app: AppDelegate { .shared }

    var body: some View {
        if app.canKeep(source) {
            let byFolder = app.isKeptByFolder(source)
            Toggle(
                isOn: Binding {
                    byFolder || app.kept.contains(source)
                } set: { on in
                    Task { await app.setKept(source, on) }
                }
            ) { title }
            .disabled(byFolder)  // kept with its folder: stopped from there
        }
    }
}

extension KeepDownloadedToggle where Title == Label<Text, Image> {
    init(source: PlaylistSource) {
        self.init(source: source) { Label("Keep Downloaded", systemImage: "arrow.down.circle") }
    }
}

/// After the name of a playlist kept downloaded, from the library or with its folder.
struct KeptMark: View {
    let source: PlaylistSource
    private var app: AppDelegate { .shared }

    var body: some View {
        if app.kept.contains(source) || app.isKeptByFolder(source) {
            Image(systemName: "arrow.down.circle.fill")
                .imageScale(.small)
                .foregroundStyle(.secondary)
                .accessibilityLabel("Kept Downloaded")
        }
    }
}

/// On the screen of a playlist kept downloaded: how much of it is here.
struct DownloadsLabel: View {
    let source: PlaylistSource
    private var app: AppDelegate { .shared }
    @State private var downloads: LibraryDatabase.Downloads?

    var body: some View {
        let isKept = app.kept.contains(source) || app.isKeptByFolder(source)
        Group {
            if isKept, let downloads, downloads.total > 0 {
                Label(
                    downloads.isComplete
                        ? "Downloaded" : "Downloading \(downloads.downloaded) of \(downloads.total)",
                    systemImage: "arrow.down.circle.fill")
            }
        }
        .task(id: [AnyHashable(source), app.libraryRevision, isKept]) {
            guard isKept else { return }
            downloads = try? await app.scanner?.database.downloads(of: source)
        }
    }
}
