import SalemCore
import SalemLibrary
import SalemSourceHTTP
import SalemSync
import SwiftUI

/// Where music comes from: one card per source (this iPhone's Documents, then each server), each opening its detail.
/// Without servers or files, how to bring music in.
struct SourcesView: View {
    private var app: AppDelegate { .shared }
    @State private var sources: [SourceSummary] = []
    @State private var loaded = false
    /// The kind of server being added.
    @State private var adding: Source.Kind?
    @State private var removing: Source?
    @State private var editing: Source?
    @State private var choosing: Source?

    var body: some View {
        cards
            .navigationTitle("Sources")
            .navigationDestination(for: SourceID.self) { SourceDetail(id: $0).backButtonHiddenOnMac() }
            .toolbar {
                // Placed by hand: in the Mac's automatic place it never showed.
                ToolbarItem(placement: .trailing) {
                    Menu("Add Server", systemImage: "plus") {
                        Button("WebDAV") { adding = .webdav }
                        Button {
                            adding = .subsonic
                        } label: {
                            Text("Subsonic")
                            Text("Navidrome, Gonic and others")
                        }
                    }
                }
            }
            .sheet(
                isPresented: Binding {
                    adding != nil
                } set: {
                    if !$0 { adding = nil }
                }
            ) {
                if let adding { ServerForm(kind: adding, editing: nil) { self.adding = nil } }
            }
            .sheet(isPresented: presence(of: $editing)) {
                if let editing { ServerForm(kind: editing.kind, editing: editing) { self.editing = nil } }
            }
            .sheet(isPresented: presence(of: $choosing)) {
                if let choosing { FolderChooser(source: choosing) { self.choosing = nil } }
            }
            .confirmRemoving($removing) { await load() }
            .refreshable { await app.refresh() }
            .task(id: app.libraryRevision) { await load() }
            .onChange(of: app.sync?.outcomes) { Task { await load() } }
            .onChange(of: adding) { Task { await load() } }
            .onChange(of: editing == nil && choosing == nil) { Task { await load() } }
    }

    private var isEmpty: Bool { loaded && sources.allSatisfy { $0.source.kind == .documents && $0.files == 0 } }

    /// A list on iOS. On the Mac, cards in a scroll view: its `List` kept a row's first height after its card grew, and
    /// showed only the name until the window was resized.
    @ViewBuilder private var cards: some View {
        #if os(macOS)
            if isEmpty {
                List { EmptySources(adding: $adding) }
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        ForEach(sources) { summary in
                            NavigationLink(value: summary.id) { card(summary).padding(12) }
                                .buttonStyle(.plain)
                                .background(.fill.quaternary, in: .rect(cornerRadius: 10))
                        }
                        if !sources.contains(where: { $0.source.kind != .documents }) {
                            AddServerSection(adding: $adding).buttonStyle(.link)
                        }
                    }
                    .padding()
                }
            }
        #else
            List {
                if isEmpty {
                    EmptySources(adding: $adding)
                } else {
                    ForEach(sources) { summary in
                        Section {
                            // By value, so the Mac's Back (`Navigation.back`) closes it.
                            NavigationLink(value: summary.id) { card(summary) }
                                .swipeActions {
                                    if summary.source.kind != .documents {
                                        Button("Remove", systemImage: "trash") { removing = summary.source }.tint(.red)
                                        PauseButton(source: summary.source)
                                    }
                                }
                        }
                    }
                    if !sources.contains(where: { $0.source.kind != .documents }) {
                        AddServerSection(adding: $adding)
                    }
                }
            }
        #endif
    }

    /// On the card, not the link: there, the Mac's click stopped opening it.
    private func card(_ summary: SourceSummary) -> some View {
        SourceCard(summary: summary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(.rect)
            .contextMenu {
                SourceMenu(source: summary.source, editing: $editing, choosing: $choosing, removing: $removing)
            }
    }

    /// Whether a sheet for `value` shows; closing it clears `value`.
    private func presence<Value>(of value: Binding<Value?>) -> Binding<Bool> {
        Binding {
            value.wrappedValue != nil
        } set: {
            if !$0 { value.wrappedValue = nil }
        }
    }

    private func load() async {
        guard let all = await app.read("Sources", { try await $0.sources() }) else { return }
        var summaries: [SourceSummary] = []
        for source in all {
            guard let id = source.id, let summary = await app.read("Source summary", { try await $0.summary(of: id) })
            else { continue }
            summaries.append(SourceSummary(source: source, files: summary.files, bytes: summary.bytes))
        }
        sources = summaries
        loaded = true
    }
}

/// A source with what it holds in the library.
struct SourceSummary: Identifiable, Equatable {
    var source: Source
    var files = 0
    var bytes: Int64 = 0

    var id: SourceID { source.id ?? 0 }

    /// "3 folders · 1,204 tracks · 32 GB".
    var line: String {
        var parts: [String] = []
        if source.kind != .documents { parts.append(String(localized: "\(source.folders.count) folders")) }
        parts.append(String(localized: "\(files) tracks"))
        if files > 0 { parts.append(bytes.formatted(.byteCount(style: .file))) }
        return parts.joined(separator: " · ")
    }
}

/// A source, collapsed: its name, what it's doing or how its last sync went, and what it holds.
private struct SourceCard: View {
    let summary: SourceSummary
    private var app: AppDelegate { .shared }

    var body: some View {
        let status = SourceStatus(of: summary.source, in: app.sync)
        VStack(alignment: .leading, spacing: 6) {
            Label(
                summary.source.name,
                systemImage: summary.source.kind == .documents ? Platform.deviceSymbol : "server.rack"
            )
            .font(.headline)
            StatusLine(status: status)
            Text(summary.line).font(.subheadline).foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
    }
}

/// A source's actions, in its context menu: syncing it, and for a server its folders, account and removal.
private struct SourceMenu: View {
    let source: Source
    @Binding var editing: Source?
    @Binding var choosing: Source?
    @Binding var removing: Source?
    private var app: AppDelegate { .shared }

    var body: some View {
        let status = SourceStatus(of: source, in: app.sync)
        Button("Sync Now", systemImage: "arrow.triangle.2.circlepath") {
            Task { await app.sync?.sync(source, retryingFailures: true) }
        }
        .disabled(status.isSyncing || status.action == .resume)
        // Where to add or delete what's in it by hand, Received included.
        if source.kind == .documents {
            ShowInFinderButton(url: .documentsDirectory)
        }
        if source.kind != .documents {
            PauseButton(source: source)
            Divider()
            Button("Choose Folders…", systemImage: "folder") { choosing = source }
            Button("Edit Server…", systemImage: "pencil") { editing = source }
            Divider()
            Button("Remove Server…", systemImage: "trash", role: .destructive) { removing = source }
        }
    }
}

/// The status text, red for a problem, with a progress bar while syncing.
struct StatusLine: View {
    let status: SourceStatus

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(status.text)
                .font(.subheadline)
                .foregroundStyle(status.isProblem ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
            if status.isSyncing {
                if let progress = status.progress { ProgressView(value: progress) } else { ProgressView(value: 0) }
            }
        }
    }
}

/// What a source is doing, or how its last job went, in a few words; what the user can do about it.
struct SourceStatus {
    enum Action { case syncNow, signIn, chooseFolders, resume }

    var text: String
    var isProblem = false
    var isSyncing = false
    /// 0 to 1, by bytes, once a server's downloads are planned.
    var progress: Double?
    var action = Action.syncNow

    @MainActor
    init(of source: Source, in sync: SyncCenter?) {
        let id = source.id ?? 0
        if sync?.paused.contains(id) == true {
            text = String(localized: "Paused")
            action = .resume
            return
        }
        switch sync?.states[id] {
        case .waiting?:
            text = String(localized: "Waiting to sync")
            isSyncing = true
            return
        case .syncing(let progress?)? where progress.totalFiles > 0 && progress.readingTags:
            text = String(
                localized: "Adding \(progress.files) of \(String(localized: "\(progress.totalFiles) tracks"))")
            isSyncing = true
            self.progress = progress.fraction
            return
        case .syncing(let progress?)? where progress.totalFiles > 0:
            let bytes = progress.bytes.formatted(.byteCount(style: .file))
            let total = progress.totalBytes.formatted(.byteCount(style: .file))
            let tracks = String(localized: "\(progress.totalFiles) tracks")
            text = String(localized: "Downloading \(progress.files) of \(tracks) · \(bytes) of \(total)")
            // Downloads wait for Wi-Fi on their own (URLSession): say so instead of a count that doesn't move.
            if sync?.isOnlyExpensiveNetwork == true && AppDelegate.wifiOnly {
                text = String(localized: "Waiting for Wi-Fi")
            }
            isSyncing = true
            self.progress = progress.fraction
            return
        case .syncing?:
            text = String(localized: "Checking for changes…")
            isSyncing = true
            return
        case nil: break
        }
        if source.kind != .documents && source.folders.isEmpty {
            text = String(localized: "No folders chosen")
            action = .chooseFolders
            return
        }
        switch sync?.outcomes[id] {
        case .failed(let message)?:
            text = String(localized: "Couldn't sync: \(message)")
            isProblem = true
            return
        case .finished(let report)?:
            switch report.stopped {
            case .unauthorized?:
                text = message(for: RemoteSourceError.unauthorized)
                isProblem = true
                action = .signIn
                return
            case .unreachable? where sync?.isOnlyExpensiveNetwork == true && AppDelegate.wifiOnly:
                text = String(localized: "Waiting for Wi-Fi")
                return
            case .unreachable?:
                text = message(for: RemoteSourceError.unreachable)
                isProblem = true
                return
            case .notEnoughSpace(let needed, let available)?:
                let missing = (needed - available).formatted(.byteCount(style: .file))
                text = String(localized: "Needs \(missing) more free space")
                isProblem = true
                return
            case nil:
                if !report.unlisted.isEmpty {
                    text = String(localized: "Some folders couldn't be read")
                    isProblem = true
                    return
                }
            }
            let synced = Self.synced(source)
            text = report.failures.isEmpty ? synced : String(localized: "\(synced) · \(report.failures.count) skipped")
        case nil:
            text = Self.synced(source)
        }
    }

    private static func synced(_ source: Source) -> String {
        guard let synced = source.syncedAt else { return String(localized: "Not synced yet") }
        return synced.timeIntervalSinceNow > -60
            ? String(localized: "Synced just now")
            : String(localized: "Synced \(synced.formatted(.relative(presentation: .named)))")
    }
}

/// No servers and no files yet: what Salem plays, and the two ways to bring music in.
private struct EmptySources: View {
    @Binding var adding: Source.Kind?

    var body: some View {
        Section {
            VStack(spacing: 10) {
                Image(systemName: "externaldrive.fill").font(.largeTitle).foregroundStyle(.tint)
                Text("Your Music Lives Here").font(.title3.bold())
                Text(
                    "Salem plays your own FLAC, ALAC, AAC, MP3, WAV and AIFF files, fully offline. Every folder becomes a playlist."
                )
                .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(.vertical)
        }
        AddServerSection(adding: $adding)
        CopyFilesSection()
    }
}

/// Until there's a server: the way to add one.
private struct AddServerSection: View {
    @Binding var adding: Source.Kind?

    var body: some View {
        Section {
            Button("Add WebDAV Server", systemImage: "server.rack") { adding = .webdav }
            Button("Add Subsonic Server", systemImage: "music.note.house") { adding = .subsonic }
        } footer: {
            Text("Syncs the folders you choose from your own server.")
        }
    }
}

/// How to copy music into Documents by hand. On the Mac, Documents is in the app's container: Finder opens it.
struct CopyFilesSection: View {
    var body: some View {
        #if os(macOS)
            Section {
                ShowInFinderButton("Show Salem's Folder in Finder", url: .documentsDirectory)
            } header: {
                Text("Copy Files Directly")
            } footer: {
                Text("Drop folders into it.")
            }
        #else
            ios
        #endif
    }

    private var ios: some View {
        Section("Copy Files Directly") {
            Label {
                Text("Copy with Finder")
                Text("On a Mac, open your iPhone in Finder, choose Files › Salem, and drag folders in.")
            } icon: {
                Image(systemName: "laptopcomputer")
            }
            Label {
                Text("On My iPhone")
                Text("Drop folders into Salem's folder in the Files app.")
            } icon: {
                Image(systemName: "folder")
            }
        }
    }
}

/// Pause Syncing, or Resume Syncing for a paused server.
struct PauseButton: View {
    let source: Source
    private var app: AppDelegate { .shared }

    var body: some View {
        if app.sync?.paused.contains(source.id ?? 0) == true {
            Button("Resume Syncing", systemImage: "play") { Task { await app.sync?.resume(source) } }
        } else {
            Button("Pause Syncing", systemImage: "pause") { Task { await app.sync?.pause(source) } }
        }
    }
}

extension View {
    /// Asks before removing a server and its music; `then` runs once it's gone.
    func confirmRemoving(_ source: Binding<Source?>, then: @escaping () async -> Void) -> some View {
        modifier(ConfirmRemoving(source: source, then: then))
    }
}

private struct ConfirmRemoving: ViewModifier {
    @Binding var source: Source?
    let then: () async -> Void
    private var app: AppDelegate { .shared }

    func body(content: Content) -> some View {
        content.confirmationDialog(
            "Remove \(source?.name ?? "")?",
            isPresented: Binding {
                source != nil
            } set: {
                if !$0 { source = nil }
            },
            presenting: source
        ) { source in
            Button("Remove Server", role: .destructive) {
                Task {
                    await app.servers.remove(source)
                    await then()
                }
            }
        } message: { _ in
            Text("Its music is deleted from this iPhone.")
        }
    }
}
