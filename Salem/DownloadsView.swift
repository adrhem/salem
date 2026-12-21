import SalemCore
import SalemLibrary
import SalemSync
import SwiftUI

/// What's on this device (plan D25): the space it takes, what's kept downloaded, and every folder of every server to
/// keep or not, at any depth. Sources says where music comes from; this, what stays here.
struct DownloadsView: View {
    private var app: AppDelegate { .shared }
    @AppStorage(.cacheSizeGB) private var cacheSize = 10
    @State private var servers: [Source] = []
    /// Each server's folders under the ones it syncs, by path.
    @State private var folders: [SourceID: [RemotePath]] = [:]
    /// Folders with a subfolder in the list, and how deep each server's shallowest one is.
    @State private var parents: [SourceID: Set<RemotePath>] = [:]
    @State private var baseDepth: [SourceID: Int] = [:]
    @State private var kept: [PlaylistSummary] = []
    @State private var keptBytes: Int64 = 0
    @State private var freeBytes: Int64?
    @State private var query = ""
    @State private var removingAll = false
    @State private var clearing = false

    var body: some View {
        List {
            if query.isEmpty, !servers.isEmpty {
                syncNow
                space
                keptSection
            }
            ForEach(servers) { server in
                if let id = server.id, let shown = filtered(folders[id] ?? []), !shown.isEmpty {
                    Section(server.name) {
                        ForEach(shown, id: \.self) { path in
                            FolderRow(
                                sourceID: id, path: path, isParent: parents[id]?.contains(path) == true,
                                depth: query.isEmpty ? depth(of: path) - (baseDepth[id] ?? 0) : nil)
                        }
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

    /// Apart and filled, so a tap meant for it never lands on Clear Cache or Remove All Downloads.
    private var syncNow: some View {
        Section {
            Button {
                for server in servers { Task { await app.sync?.sync(server) } }
            } label: {
                Label("Sync Now", systemImage: "arrow.triangle.2.circlepath")
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(app.kept.isEmpty)
            .listRowInsets(EdgeInsets())
            .listRowBackground(Color.clear)
        }
    }

    /// The space Salem takes here, and the ways to free it. On the Mac, each removal sits by the size it frees.
    private var space: some View {
        Section {
            #if os(macOS)
                LabeledContent("Downloaded") {
                    HStack {
                        Text(keptBytes.formatted(.byteCount(style: .file)))
                        removeAllButton.labelStyle(.iconOnly).buttonStyle(.borderless)
                            .help("Remove All Downloads")
                    }
                }
                LabeledContent("In Cache") {
                    HStack {
                        Text(cacheUsed.formatted(.byteCount(style: .file)))
                        clearCacheButton.labelStyle(.iconOnly).buttonStyle(.borderless)
                            .help("Clear Cache")
                    }
                }
            #else
                LabeledContent("Downloaded", value: keptBytes.formatted(.byteCount(style: .file)))
                LabeledContent("In Cache", value: cacheUsed.formatted(.byteCount(style: .file)))
            #endif
            if let freeBytes {
                LabeledContent("Available", value: freeBytes.formatted(.byteCount(style: .file)))
            }
            Picker("Cache Size", selection: $cacheSize) {
                ForEach(AppDelegate.cacheSizes, id: \.self) { Text("\($0) GB") }
            }
            .onChange(of: cacheSize) { app.sync?.cacheLimit = AppDelegate.cacheLimit }
            #if !os(macOS)
                clearCacheButton
                removeAllButton
            #endif
        } footer: {
            Text("The cache holds what played from a server; downloads don't count.")
        }
    }

    private var cacheUsed: Int64 { app.sync?.cacheUsed ?? 0 }

    private var clearCacheButton: some View {
        Button("Clear Cache", systemImage: "trash", role: .destructive) { clearing = true }
            .tint(.red)  // red whatever the accent: the text with the tint, the icon with the style
            .foregroundStyle(.red)
            .disabled(cacheUsed == 0)
            .confirmationDialog(
                "Tracks download again as they play. The one playing and the next two stay.",
                isPresented: $clearing, titleVisibility: .visible
            ) {
                Button("Clear Cache", role: .destructive) { Task { await app.sync?.clearCache() } }
            }
    }

    private var removeAllButton: some View {
        Button("Remove All Downloads", systemImage: "trash", role: .destructive) { removingAll = true }
            .tint(.red)
            .foregroundStyle(.red)
            .disabled(app.kept.isEmpty && cacheUsed == 0)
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
        .tint(.red)  // a swipe action takes the accent otherwise
    }

    /// `paths` whose name or path matches the search; all of them without one.
    private func filtered(_ paths: [RemotePath]) -> [RemotePath]? {
        query.isEmpty ? paths : paths.filter { $0.localizedStandardContains(query) }
    }

    private func load() async {
        let sources =
            (await app.read("Downloads servers") { try await $0.sources() } ?? []).filter {
                $0.kind == .webdav || $0.kind == .subsonic
            }
        let all = await app.read("Downloads folders") { try await $0.allFolders() } ?? []
        var byServer: [SourceID: [RemotePath]] = [:]
        for source in sources {
            guard let id = source.id else { continue }
            let synced = FolderChoice(source.folders)
            // By component, so a folder's subfolders follow it (a plain sort puts "Albums 2" between them).
            byServer[id] = all.filter { $0.sourceID == id && synced.covers($0.path) }.map(\.path)
                .sorted {
                    $0.split(separator: "/").lexicographicallyPrecedes($1.split(separator: "/")) {
                        $0.localizedStandardCompare($1) == .orderedAscending
                    }
                }
        }
        let withParents = byServer.mapValues { paths in
            Set(paths.compactMap { path in path.lastIndex(of: "/").map { String(path[..<$0]) } })
        }
        var summaries: [PlaylistSummary] = []
        for source in app.kept {
            if let summary = await app.read("Kept summary", { try await $0.summary(of: source) }) {
                summaries.append(summary)
            }
        }
        (servers, folders, parents) = (sources, byServer, withParents)
        baseDepth = byServer.mapValues { paths in paths.map(depth(of:)).min() ?? 0 }
        kept = summaries.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        keptBytes = await app.read("Kept bytes") { try await $0.keptBytes() } ?? 0
        freeBytes =
            try? URL.documentsDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            .volumeAvailableCapacityForImportantUsage
    }

    private func depth(of path: RemotePath) -> Int { path.count(where: { $0 == "/" }) }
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

/// A folder of a server, kept downloaded or not. In the full list, indented under the folder it's in, which stands
/// out when it has subfolders; in search results, flat, with the folder it's in below.
private struct FolderRow: View {
    let sourceID: SourceID
    let path: RemotePath
    let isParent: Bool
    /// Levels below the server's shallowest folder; nil while searching.
    let depth: Int?

    var body: some View {
        let (parent, name) =
            path.lastIndex(of: "/").map { (String(path[..<$0]), String(path[path.index(after: $0)...])) }
            ?? (nil, path)
        KeepDownloadedToggle(source: .folder(sourceID: sourceID, path: path)) {
            VStack(alignment: .leading) {
                if isParent {
                    Label(name, systemImage: "folder.fill").fontWeight(.semibold)
                } else {
                    Text(name)
                }
                if depth == nil, let parent { Text(parent).font(.subheadline).foregroundStyle(.secondary) }
            }
            .lineLimit(1)
            .padding(.leading, CGFloat(depth ?? 0) * 16)
        }
    }
}
