import SalemCore
import SalemLibrary
import SalemSync
import SwiftUI

/// What's on this device (plan D25): the space it takes, what's kept downloaded, and every folder of every server to
/// keep or not, at any depth. Sources says where music comes from; this, what stays here.
struct DownloadsView: View {
    private var app: AppDelegate { .shared }
    @AppStorage(AppDelegate.cacheSizeKey) private var cacheSize = 10
    @State private var servers: [Source] = []
    /// Each server's folders under the ones it syncs, by path.
    @State private var folders: [SourceID: [RemotePath]] = [:]
    @State private var kept: [PlaylistSummary] = []
    @State private var keptBytes: Int64 = 0
    @State private var freeBytes: Int64?
    @State private var query = ""
    @State private var removingAll = false
    @State private var clearing = false

    var body: some View {
        List {
            if query.isEmpty {
                space
                keptSection
            }
            ForEach(servers) { server in
                if let id = server.id, let shown = filtered(folders[id] ?? []), !shown.isEmpty {
                    Section(server.name) {
                        ForEach(shown, id: \.self) { path in FolderRow(sourceID: id, path: path) }
                    }
                }
            }
        }
        .navigationTitle("Downloads")
        .searchable(text: $query, placement: .libraryDrawer, prompt: "Folders")
        .overlay {
            if servers.isEmpty {
                ContentUnavailableView(
                    "No servers yet", systemImage: "arrow.down.circle",
                    description: Text("Add one in Sources, then keep its folders here."))
            }
        }
        .refreshable { await load() }
        .task(id: app.libraryRevision) { await load() }
        .onChange(of: app.kept) { Task { await load() } }
    }

    /// The space Salem takes here, and the ways to free it or fill it.
    private var space: some View {
        Section {
            LabeledContent("Downloaded", value: keptBytes.formatted(.byteCount(style: .file)))
            LabeledContent("In Cache", value: (app.sync?.cacheUsed ?? 0).formatted(.byteCount(style: .file)))
            if let freeBytes {
                LabeledContent("Available", value: freeBytes.formatted(.byteCount(style: .file)))
            }
            Picker("Cache Size", selection: $cacheSize) {
                ForEach(AppDelegate.cacheSizes, id: \.self) { Text("\($0) GB") }
            }
            .onChange(of: cacheSize) { app.sync?.cacheLimit = AppDelegate.cacheLimit }
            Button("Sync Now", systemImage: "arrow.triangle.2.circlepath") {
                for server in servers { Task { await app.sync?.sync(server) } }
            }
            .disabled(app.kept.isEmpty)
            Button("Clear Cache", role: .destructive) { clearing = true }
                .tint(.red)  // red whatever the accent
                .disabled((app.sync?.cacheUsed ?? 0) == 0)
                .confirmationDialog(
                    "Tracks download again as they play. The one playing and the next two stay.",
                    isPresented: $clearing, titleVisibility: .visible
                ) {
                    Button("Clear Cache", role: .destructive) { Task { await app.sync?.clearCache() } }
                }
            Button("Remove All Downloads", role: .destructive) { removingAll = true }
                .tint(.red)
                .disabled(app.kept.isEmpty && (app.sync?.cacheUsed ?? 0) == 0)
                .confirmationDialog(
                    "Everything plays from its server again, downloaded as it plays.",
                    isPresented: $removingAll, titleVisibility: .visible
                ) {
                    Button("Remove All Downloads", role: .destructive) {
                        Task {
                            for source in app.kept { await app.setKept(source, false) }
                            await app.sync?.clearCache()
                        }
                    }
                }
        } footer: {
            Text("The cache holds what played from a server; downloads don't count.")
        }
    }

    @ViewBuilder private var keptSection: some View {
        if !kept.isEmpty {
            Section("Always Downloaded") {
                ForEach(kept) { summary in
                    NavigationLink(value: summary.source) { KeptRow(summary: summary) }
                        .contextMenu { remove(summary.source) }
                        .swipeActions { remove(summary.source) }
                }
            }
        }
    }

    private func remove(_ source: PlaylistSource) -> some View {
        Button("Remove Download", systemImage: "minus.circle", role: .destructive) {
            Task { await app.setKept(source, false) }
        }
    }

    /// `paths` whose name or path matches the search; all of them without one.
    private func filtered(_ paths: [RemotePath]) -> [RemotePath]? {
        query.isEmpty ? paths : paths.filter { $0.localizedStandardContains(query) }
    }

    private func load() async {
        guard let database = app.scanner?.database else { return }
        let sources = ((try? await database.sources()) ?? []).filter { $0.kind == .webdav || $0.kind == .subsonic }
        let all = (try? await database.allFolders()) ?? []
        var byServer: [SourceID: [RemotePath]] = [:]
        for source in sources {
            guard let id = source.id else { continue }
            let synced = FolderChoice(source.folders)
            byServer[id] = all.filter { $0.sourceID == id && synced.covers($0.path) }.map(\.path)
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        }
        var summaries: [PlaylistSummary] = []
        for source in app.kept {
            if let summary = try? await database.summary(of: source) { summaries.append(summary) }
        }
        (servers, folders) = (sources, byServer)
        kept = summaries.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        keptBytes = (try? await database.keptBytes()) ?? 0
        freeBytes =
            try? URL.documentsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
    }
}

/// A playlist kept downloaded: its cover and name, and how much of it is here.
private struct KeptRow: View {
    let summary: PlaylistSummary

    var body: some View {
        HStack(spacing: 12) {
            PlaylistCover(source: summary.source, title: summary.title, artworkIDs: summary.artworkIDs, size: 40)
                .frame(width: 40, height: 40)
                .clipShape(.rect(cornerRadius: 6))
            VStack(alignment: .leading) {
                Text(summary.title)
                DownloadsLabel(source: summary.source)
                    .labelStyle(.titleOnly)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
        }
    }
}

/// A folder of a server, with the folder it's in, kept downloaded or not.
private struct FolderRow: View {
    let sourceID: SourceID
    let path: RemotePath

    var body: some View {
        let (parent, name) =
            path.lastIndex(of: "/").map { (String(path[..<$0]), String(path[path.index(after: $0)...])) }
            ?? (nil, path)
        KeepDownloadedToggle(source: .folder(sourceID: sourceID, path: path)) {
            VStack(alignment: .leading) {
                Text(name)
                if let parent { Text(parent).font(.subheadline).foregroundStyle(.secondary) }
            }
            .lineLimit(1)
        }
    }
}
