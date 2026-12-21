import SalemCore
import SalemLibrary
import SalemSync
import SwiftUI

/// One source: its status, folders, skipped files and account, and Remove.
struct SourceDetail: View {
    let id: SourceID
    private var app: AppDelegate { .shared }
    @Environment(\.dismiss) private var dismiss
    @State private var summary: SourceSummary?
    @State private var skipped: [LibraryScanner.Failure] = []
    @State private var editing = false
    @State private var choosing = false
    @State private var removing: Source?

    var body: some View {
        Form {
            if let summary {
                let source = summary.source
                let status = SourceStatus(of: source, in: app.sync)
                #if os(macOS)
                    Section { header(summary, status: status) }
                #else
                    actions(summary, status: status)
                #endif
                if source.kind != .documents {
                    let folders = source.folders.sorted(
                        using: KeyPathComparator(\.self, comparator: .localizedStandard))
                    Section {
                        ForEach(folders, id: \.self) { folder in
                            Text(folder)
                                // The Mac's way to remove one, where there's no swipe; a long press on iOS.
                                .contextMenu {
                                    Button("Remove Folder", systemImage: "minus.circle", role: .destructive) {
                                        remove([folder], from: source)
                                    }
                                }
                        }
                        .onDelete { offsets in remove(offsets.map { folders[$0] }, from: source) }
                        Button("Choose Folders…") { choosing = true }
                    } header: {
                        Text("Folders")
                    } footer: {
                        Text("Downloaded as they play, or kept in Downloads.")
                    }
                }
                if !skipped.isEmpty {
                    Section("Skipped Files") {
                        ForEach(skipped.prefix(5), id: \.path) { SkippedRow(failure: $0) }
                        if skipped.count > 5 {
                            NavigationLink("Show All (\(skipped.count.formatted()))") {
                                List(skipped, id: \.path) { SkippedRow(failure: $0) }
                                    .navigationTitle("Skipped Files")
                            }
                        }
                    }
                }
                if source.kind != .documents {
                    Section("Account") {
                        LabeledContent("Address", value: source.url?.absoluteString ?? "")
                        if let user = source.user { LabeledContent("User", value: user) }
                        #if os(iOS)  // the Mac's are in its header
                            Button("Edit Server…") { editing = true }
                        #endif
                    }
                    #if os(iOS)
                        Section {
                            Button("Remove Server", role: .destructive) { removing = source }
                        }
                    #endif
                } else {
                    CopyFilesSection()
                }
            }
        }
        .formStyle(.grouped)  // the Mac's settings look; the iPhone's Form already is
        .navigationTitle(summary?.source.name ?? "")
        .inlineNavigationTitle()
        .sheet(isPresented: $editing) {
            if let source = summary?.source { ServerForm(kind: source.kind, editing: source) { editing = false } }
        }
        .sheet(isPresented: $choosing) {
            if let source = summary?.source { FolderChooser(source: source) { choosing = false } }
        }
        .confirmRemoving($removing) { dismiss() }
        .task(id: app.libraryRevision) { await load() }
        .onChange(of: app.sync?.outcomes) { Task { await load() } }
        .onChange(of: app.sync?.states[id] == nil) { Task { await load() } }
        .onChange(of: editing || choosing) { Task { await load() } }
    }

    /// The iPhone's top: a problem or a sync in progress, and what can be done about it.
    @ViewBuilder private func actions(_ summary: SourceSummary, status: SourceStatus) -> some View {
        let source = summary.source
        // A problem or a sync in progress gets its own row; how the last one went sits in the footer.
        let isNews = status.isProblem || status.isSyncing
        Section {
            if isNews { StatusLine(status: status) }
            switch status.action {
            case .signIn: Button("Sign In…") { editing = true }
            case .chooseFolders: Button("Choose Folders…") { choosing = true }
            case .resume: PauseButton(source: source).labelStyle(.titleOnly)
            case .syncNow:
                Button("Sync Now") { Task { await app.sync?.sync(source, retryingFailures: true) } }
                    .disabled(status.isSyncing)
            }
            if source.kind != .documents && status.action != .resume {
                PauseButton(source: source).labelStyle(.titleOnly)
            }
        } footer: {
            HStack(alignment: .firstTextBaseline) {
                Text(summary.line)
                Spacer(minLength: 12)
                if !isNews { Text(status.text).multilineTextAlignment(.trailing) }
            }
        }
    }

    /// The Mac's top: the source, what it's doing and holds, and everything that can be done with it, in one place.
    private func header(_ summary: SourceSummary, status: SourceStatus) -> some View {
        let source = summary.source
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: source.kind == .documents ? Platform.deviceSymbol : "server.rack")
                    .font(.largeTitle)
                    .foregroundStyle(.tint)
                    .frame(width: 44)
                VStack(alignment: .leading, spacing: 4) {
                    Text(source.name).font(.title2.bold())
                    StatusLine(status: status)
                    Text(summary.line).foregroundStyle(.secondary)
                }
            }
            HStack {
                switch status.action {
                case .signIn: Button("Sign In…") { editing = true }
                case .chooseFolders: Button("Choose Folders…") { choosing = true }
                case .resume: PauseButton(source: source)
                case .syncNow:
                    Button("Sync Now") { Task { await app.sync?.sync(source, retryingFailures: true) } }
                        .disabled(status.isSyncing)
                }
                if source.kind != .documents && status.action != .resume { PauseButton(source: source) }
                Spacer()
                if source.kind != .documents {
                    Button("Edit Server…") { editing = true }
                    Button("Remove Server…", role: .destructive) { removing = source }
                }
            }
            .labelStyle(.titleOnly)
        }
        .padding(.vertical, 4)
    }

    /// Stops syncing `removed`; what they brought goes with the next sync.
    private func remove(_ removed: [RemotePath], from source: Source) {
        var changed = source
        changed.folders = source.folders.filter { !removed.contains($0) }
        Task {
            do {
                try await app.servers.save(changed, password: nil)
            } catch {
                app.reportFailure("Remove folder", error)
            }
            await load()
        }
    }

    private func load() async {
        guard let scanner = app.scanner,
            let source = await app.read("Source detail", { try await $0.source(id) }),
            let counts = await app.read("Source counts", { try await $0.summary(of: id) })
        else { return }
        summary = SourceSummary(source: source, files: counts.files, bytes: counts.bytes)
        // Asked between jobs only: during one, a file being imported reads as one that stopped the app.
        guard app.sync?.states[id] == nil else { return }
        var failures = await app.read("Skipped files") { _ in try await scanner.skippedFiles(of: id) } ?? []
        // Downloads that failed this launch aren't remembered: only the last job's report has them.
        if case .finished(let report)? = app.sync?.outcomes[id] {
            let known = Set(failures.map(\.path))
            failures += report.failures.filter { !known.contains($0.path) }
        }
        skipped = failures.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }
}

/// A file that wasn't imported, and why.
private struct SkippedRow: View {
    let failure: LibraryScanner.Failure

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(failure.path).lineLimit(2).truncationMode(.middle)
            Text(message(for: failure.reason)).font(.subheadline).foregroundStyle(.secondary)
        }
    }
}
