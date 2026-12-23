import SalemCore
import SalemLibrary
import SalemSync
import SwiftUI
import UniformTypeIdentifiers

// Sync between devices (plan D31): UI for exporting, importing and reviewing `.salem` package sync.

extension UTType {
    /// A `.salem` package, declared in the Info.plist: a zip, so any zip tool opens it.
    static let salemPackage = UTType(exportedAs: "me.bincat.salem.package", conformingTo: .zip)
}

/// What Export writes.
struct SalemPackageFile: FileDocument {
    static let readableContentTypes: [UTType] = [.salemPackage]
    var data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// Export and Import, in Settings › Sync.
struct OtherDevicesSection: View {
    private var app: AppDelegate { .shared }
    @State private var exported: SalemPackageFile?
    @State private var importing = false
    @State private var failure: String?
    @AppStorage(.devicesThrough) private var through = ""
    /// The WebDAV servers: a Subsonic one has no files of its own to leave packages in.
    @State private var servers: [Source] = []

    private func lastSync(_ date: Date) -> some View {
        LabeledContent("Last Sync") { Text(date, format: .relative(presentation: .named)) }
    }

    var body: some View {
        Section {
            Picker("Sync Through", selection: $through) {
                Text("Off").tag("")
                Text(verbatim: "iCloud").tag(DeviceSyncCoordinator.iCloud)
                ForEach(servers, id: \.sharedID) { Text($0.name).tag($0.sharedID) }
            }
            .onChange(of: through) { app.devices.sync() }
            if !through.isEmpty {
                HStack {
                    Button("Sync Now") { app.devices.sync() }.disabled(app.devices.isSyncing)
                    if app.devices.isSyncing {
                        Spacer()
                        ProgressView().controlSize(.small)
                    }
                }
                if let failure = app.devices.failure {
                    LabeledContent("Last Sync") { Text(failure).foregroundStyle(.red) }
                } else if let date = app.devices.syncedAt {
                    // What the latest sync that took something took opens from here.
                    #if os(iOS)
                        if let changes = app.devices.changes {
                            NavigationLink {
                                DevicesChangesView(changes: changes)
                            } label: {
                                lastSync(date)
                            }
                        } else {
                            lastSync(date)
                        }
                    #else
                        LabeledContent("Last Sync") {
                            Text(date, format: .relative(presentation: .named))
                            if let changes = app.devices.changes {
                                Button("Show Changes\u{2026}") { app.devices.show(changes) }
                            }
                        }
                    #endif
                }
            }
            Button("Export Library…") {
                Task {
                    do {
                        let package = try await app.devices.syncDevices(with: []).package
                        exported = SalemPackageFile(data: try await Task.detached { try package.data() }.value)
                    } catch {
                        failure = message(for: error)
                    }
                }
            }
            Button("Import Library…") { importing = true }
        } header: {
            Text("Other Devices")
        } footer: {
            Text("Sources, playlists, rules and plays; never music.")
        }
        .task(id: app.libraryRevision) {
            servers = (await app.read("Sync servers") { try await $0.sources() } ?? []).filter { $0.kind == .webdav }
        }
        .fileExporter(
            isPresented: Binding {
                exported != nil
            } set: {
                if !$0 { exported = nil }
            }, document: exported,
            contentType: .salemPackage, defaultFilename: "Salem \(Date.now.formatted(.iso8601.year().month().day()))"
        ) { result in
            if case .failure(let error) = result { failure = message(for: error) }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.salemPackage]) { result in
            Task {
                do {
                    try await app.devices.importPackage(at: try result.get())
                } catch {
                    failure = message(for: error)
                }
            }
        }
        .alert(
            "Couldn\u{2019}t Sync",
            isPresented: Binding {
                failure != nil
            } set: {
                if !$0 { failure = nil }
            }
        ) {
        } message: {
            Text(failure ?? "")
        }
    }
}

/// What a sync took from other devices (plan D31): after an import, and from Last Sync.
struct DevicesChangesView: View {
    let changes: DevicesChanges

    var body: some View {
        let summary = changes.summary
        List {
            if let date = changes.date {
                LabeledContent("Synced") { Text(date, format: .relative(presentation: .named)) }
            }
            if summary.isEmpty {
                ContentUnavailableView(
                    "Nothing New", systemImage: "checkmark.circle",
                    description: Text("This library already had everything in it."))
            }
            if !(summary.serversAdded + summary.serversChanged + summary.serversRemoved).isEmpty {
                Section("Servers") {
                    rows(summary.serversAdded, String(localized: "Added"))
                    rows(summary.serversChanged, String(localized: "Changed"))
                    rows(summary.serversRemoved, String(localized: "Removed"))
                }
            }
            if !(summary.playlistsCreated + summary.playlistsChanged + summary.playlistsDeleted).isEmpty
                || summary.playlistRulesChanged > 0
            {
                Section("Playlists") {
                    rows(summary.playlistsCreated, String(localized: "Created"))
                    rows(summary.playlistsChanged, String(localized: "Edited"))
                    rows(summary.playlistsDeleted, String(localized: "Deleted"))
                    if summary.playlistRulesChanged > 0 {
                        Text(String(localized: "\(summary.playlistRulesChanged) playlists with new rules"))
                    }
                }
            }
            if !(summary.foldersHidden + summary.foldersShown).isEmpty {
                Section("Hide From Albums") {
                    rows(summary.foldersHidden, String(localized: "Hidden"))
                    rows(summary.foldersShown, String(localized: "Shown"))
                }
            }
            if summary.settingsChanged > 0 || summary.tracksWithNewPlays > 0 {
                Section {
                    if summary.settingsChanged > 0 {
                        Text(String(localized: "\(summary.settingsChanged) settings changed"))
                    }
                    if summary.tracksWithNewPlays > 0 {
                        Text(String(localized: "\(summary.tracksWithNewPlays) tracks with new plays"))
                    }
                }
            }
        }
        .navigationTitle(changes.date == nil ? "Imported" : "Last Changes")
    }

    /// One row per name, what happened to it on the right.
    private func rows(_ names: [String], _ change: String) -> some View {
        ForEach(names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }, id: \.self) {
            LabeledContent($0, value: change)
        }
    }
}

extension SharedKind {
    /// Settings › Sync: whether this device syncs this kind with others (plan D31). Each device's own, never shared.
    var defaultsKey: String { Preference.syncs(self) }
    /// Every kind syncs unless turned off, but Now Playing: off unless turned on (D31).
    var syncsByDefault: Bool { self != .playback }

    /// The kinds this device syncs with others.
    static var synced: Set<SharedKind> {
        Set(allCases.filter { UserDefaults.salem.object(forKey: $0.defaultsKey) as? Bool ?? $0.syncsByDefault })
    }

    var title: LocalizedStringKey {
        switch self {
        case .servers: "Servers"
        case .playlists: "Playlists"
        case .plays: "Plays"
        case .playback: "Now Playing"
        case .settings: "Settings"
        }
    }
}

/// What this device syncs with others, in Settings › Sync while it syncs through a server (plan D31).
struct SyncedKindsSection: View {
    @AppStorage(.devicesThrough) private var through = ""

    var body: some View {
        if !through.isEmpty {
            Section {
                ForEach(SharedKind.allCases, id: \.self) { KindToggle(kind: $0) }
            } header: {
                Text("What Syncs")
            } footer: {
                Text("Export and Import always carry everything.")
            }
        }
    }
}

private struct KindToggle: View {
    let kind: SharedKind
    @AppStorage private var isOn: Bool
    private var app: AppDelegate { .shared }

    init(kind: SharedKind) {
        self.kind = kind
        _isOn = AppStorage(wrappedValue: kind.syncsByDefault, kind.defaultsKey)
    }

    var body: some View {
        // Turned on, it merges at once.
        Toggle(kind.title, isOn: $isOn).onChange(of: isOn) { app.devices.sync() }
    }
}
