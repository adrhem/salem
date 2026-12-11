import SalemCore
import SalemLibrary
import SalemSourceHTTP
import SalemSync
import SwiftUI

#if os(macOS)
    import AppKit
#endif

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
        guard let database = app.scanner?.database, let all = try? await database.sources() else { return }
        var summaries: [SourceSummary] = []
        for source in all {
            guard let id = source.id, let summary = try? await database.summary(of: id) else { continue }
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
            Label(summary.source.name, systemImage: summary.source.kind == .documents ? deviceSymbol : "server.rack")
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
        #if os(macOS)
            // Where to add or delete what's in it by hand, Received included.
            if source.kind == .documents {
                Button("Show in Finder", systemImage: "folder") { NSWorkspace.shared.open(URL.documentsDirectory) }
            }
        #endif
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
private struct StatusLine: View {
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
private struct CopyFilesSection: View {
    var body: some View {
        #if os(macOS)
            Section {
                Button("Show Salem's Folder in Finder", systemImage: "folder") {
                    NSWorkspace.shared.open(URL.documentsDirectory)
                }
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

/// One source: its status, folders, skipped files and account, and Remove.
private struct SourceDetail: View {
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
                Image(systemName: source.kind == .documents ? deviceSymbol : "server.rack")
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
            try? await app.save(changed, password: nil)
            await load()
        }
    }

    private func load() async {
        guard let scanner = app.scanner, let source = try? await scanner.database.source(id),
            let counts = try? await scanner.database.summary(of: id)
        else { return }
        summary = SourceSummary(source: source, files: counts.files, bytes: counts.bytes)
        // Asked between jobs only: during one, a file being imported reads as one that stopped the app.
        guard app.sync?.states[id] == nil else { return }
        var failures = (try? await scanner.skippedFiles(of: id)) ?? []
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

/// Pause Syncing, or Resume Syncing for a paused server.
private struct PauseButton: View {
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
    fileprivate func confirmRemoving(_ source: Binding<Source?>, then: @escaping () async -> Void) -> some View {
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
                    await app.remove(source)
                    await then()
                }
            }
        } message: { _ in
            Text("Its music is deleted from this iPhone.")
        }
    }
}

/// Adds a server (then its folders are chosen), or edits one: name, address, and a user and password once the server
/// asks for them; checked by listing the server before saving.
private struct ServerForm: View {
    let kind: Source.Kind
    let editing: Source?
    let onDone: () -> Void
    private var app: AppDelegate { .shared }
    @State private var name = ""
    @State private var address = ""
    @State private var user = ""
    @State private var password = ""
    @State private var error: String?
    @State private var connecting = false
    /// The server asked to sign in (a `401`), the one edited has a user, or it's Subsonic (always with a user).
    @State private var showsCredentials = false
    @FocusState private var focusesUser: Bool
    /// Signed in while adding: its folders are chosen next.
    @State private var connected: Connected?
    @State private var choice = FolderChoice([])

    /// A new server that answered, and what it was asked with.
    struct Connected: Hashable {
        let source: Source
        let password: String?
        let remote: any RemoteSource

        static func == (a: Self, b: Self) -> Bool { a.source == b.source }
        func hash(into hasher: inout Hasher) { hasher.combine(source.url) }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name, prompt: Text(host ?? String(localized: "Name")))
                    TextField(
                        "Address", text: $address,
                        prompt: Text(
                            kind == .subsonic
                                ? "music.example.com or 192.168.1.20:4533" : "music.example.com or 192.168.1.20"
                        )
                    )
                    .urlKeyboard()
                    .textContentType(.URL)
                    .noAutocapitalization()
                    .autocorrectionDisabled()
                } header: {
                    Text("Server")
                } footer: {
                    if showsCredentials, let url, HTTP.isOnLocalNetwork(url) {
                        Text("Not encrypted: others on your network can see the password.")
                    }
                }
                Section {
                    if showsCredentials {
                        TextField("User", text: $user)
                            .textContentType(.username)
                            .noAutocapitalization()
                            .autocorrectionDisabled()
                            .focused($focusesUser)
                        SecureField(
                            "Password", text: $password,
                            prompt: Text(editing?.user == nil ? "Password" : "Unchanged")
                        )
                        .textContentType(.password)
                    }
                } header: {
                    if showsCredentials { Text("Credentials") }
                } footer: {
                    if let error { Text(error).foregroundStyle(.red) }
                }
            }
            .navigationTitle(
                editing != nil ? "Edit Server" : kind == .subsonic ? "Add Subsonic Server" : "Add WebDAV Server"
            )
            .inlineNavigationTitle()
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark", role: .cancel) { onDone() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if connecting {
                        ProgressView()
                    } else {
                        Button(editing == nil ? "Next" : "Save", role: .confirm) { Task { await connect() } }
                            .disabled(
                                url == nil || (kind == .subsonic && user.isEmpty)
                                    || (!user.isEmpty && editing?.user == nil && password.isEmpty))
                    }
                }
            }
            .navigationDestination(item: $connected) { connected in
                FolderBrowser(remote: connected.remote, path: "", choice: $choice) { choice in
                    var source = connected.source
                    source.folders = choice.folders.sorted()
                    try? await app.save(source, password: connected.password)
                    onDone()
                }
            }
        }
        .formStyle(.grouped)
        .sheetSizeOnMac()
        .interactiveDismissDisabled(connecting)
        .onAppear {
            showsCredentials = kind == .subsonic
            guard let editing else { return }
            (name, address, user) = (editing.name, editing.url?.absoluteString ?? "", editing.user ?? "")
            showsCredentials = showsCredentials || editing.user != nil
        }
    }

    /// The address as typed. Without a scheme: `http://` for an address on the local network (`192.168.1.20`,
    /// `nas.local`), `https://` otherwise.
    private var url: URL? {
        let typed = address.trimmingCharacters(in: .whitespaces)
        guard !typed.isEmpty else { return nil }
        if typed.contains("://") { return URL(string: typed) }
        if let local = URL(string: "http://" + typed), HTTP.isOnLocalNetwork(local) { return local }
        return URL(string: "https://" + typed)
    }

    private var host: String? { url?.host() }

    /// Lists the server's top folder, with credentials if a user is given, so a wrong address or password shows now;
    /// then saves (an edit) or goes on to choose folders (a new server). A server that asks to sign in shows the
    /// credentials' fields.
    private func connect() async {
        guard let url else { return }
        connecting = true
        defer { connecting = false }
        error = nil
        do {
            let user = user.isEmpty ? nil : user
            var password: String? = password.isEmpty ? nil : password
            let stored = editing.flatMap { old in
                old.url.flatMap { url in old.user.flatMap { try? Keychain().password(for: url, user: $0) } }
            }
            let check = user == nil ? nil : password ?? stored
            guard user == nil || check != nil, let remote = try app.browser(kind, url: url, user: user, password: check)
            else {
                throw RemoteSourceError.unauthorized
            }
            do {
                _ = try await remote.list("")
            } catch RemoteSourceError.unauthorized where !showsCredentials {
                showsCredentials = true
                focusesUser = true
                return
            }
            let trimmed = name.trimmingCharacters(in: .whitespaces)
            var source = editing ?? Source(kind: kind, name: "")
            (source.name, source.url, source.user) = (
                trimmed.isEmpty ? host ?? String(localized: "Server") : trimmed, url, user
            )
            if let editing {
                if user != nil, password == nil, url != editing.url || user != editing.user { password = stored }
                try await app.save(source, password: password, replacing: editing)
                onDone()
            } else {
                connected = Connected(source: source, password: check, remote: remote)
            }
        } catch {
            self.error = message(for: error)
        }
    }
}

/// A saved server's folders, chosen in a sheet; saving syncs it.
private struct FolderChooser: View {
    let source: Source
    let onDone: () -> Void
    private var app: AppDelegate { .shared }
    @State private var choice: FolderChoice

    init(source: Source, onDone: @escaping () -> Void) {
        self.source = source
        self.onDone = onDone
        _choice = State(initialValue: FolderChoice(source.folders))
    }

    var body: some View {
        NavigationStack {
            Group {
                if let remote = try? app.browser(for: source) {
                    FolderBrowser(remote: remote, path: "", choice: $choice) { choice in
                        var source = source
                        source.folders = choice.folders.sorted()
                        try? await app.save(source, password: nil)
                        onDone()
                    }
                } else {
                    ContentUnavailableView(
                        "Sign In First", systemImage: "key",
                        description: Text(message(for: RemoteSourceError.unauthorized)))
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark", role: .cancel) { onDone() }
                }
            }
        }
        .sheetSizeOnMac()
    }
}

/// One level of a server's folders, listed as it opens: a checkmark chooses a folder (with everything inside it), a
/// tap opens it. Every level edits the same choice and can save it.
private struct FolderBrowser: View {
    let remote: any RemoteSource
    let path: RemotePath
    @Binding var choice: FolderChoice
    let onSave: (FolderChoice) async -> Void
    @State private var folders: [RemotePath]?
    @State private var error: String?
    @State private var saving = false

    var body: some View {
        List {
            if let error {
                Text(error).foregroundStyle(.red)
                Button("Try Again") { Task { await load() } }
            } else if let folders {
                if folders.isEmpty { Text("No folders inside.").foregroundStyle(.secondary) }
                ForEach(folders, id: \.self) { folder in
                    let covered = choice.covers(folder)
                    let inherited = covered && !choice.folders.contains(folder)
                    HStack {
                        Button {
                            choice.toggle(folder)
                        } label: {
                            let partly = !covered && choice.hasChosen(inside: folder)
                            Image(
                                systemName: covered ? "checkmark.circle.fill" : partly ? "minus.circle.fill" : "circle"
                            )
                            .font(.title2)
                            .foregroundStyle(covered || partly ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                        }
                        .buttonStyle(.borderless)
                        .disabled(inherited)
                        .accessibilityLabel(name(of: folder))
                        .accessibilityAddTraits(covered ? .isSelected : [])
                        NavigationLink(name(of: folder)) {
                            FolderBrowser(remote: remote, path: folder, choice: $choice, onSave: onSave)
                        }
                    }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity)
            }
        }
        .navigationTitle(path.isEmpty ? String(localized: "Choose Folders") : name(of: path))
        .inlineNavigationTitle()
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                if saving {
                    ProgressView()
                } else {
                    Button("Save", systemImage: "checkmark", role: .confirm) {
                        saving = true
                        Task { await onSave(choice) }
                    }
                    .disabled(choice.folders.isEmpty)
                }
            }
        }
        .task { await load() }
    }

    private func name(of folder: RemotePath) -> String {
        folder.split(separator: "/").last.map(String.init) ?? folder
    }

    private func load() async {
        error = nil
        do {
            folders = try await remote.list(path).filter(\.isDirectory).map(\.path)
                .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        } catch {
            self.error = message(for: error)
        }
    }
}

/// The device the app runs on, for its own music: "On This iPad" beside an iPad.
@MainActor private var deviceSymbol: String {
    #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
    #else
        "laptopcomputer"
    #endif
}
