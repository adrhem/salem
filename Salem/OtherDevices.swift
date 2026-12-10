import CloudKit
import SalemCore
import SalemLibrary
import SalemSourceWebDAV
import SalemSync
import SwiftUI
import UniformTypeIdentifiers

// Sync between devices (plan D31): a `.salem` package exported to a file, or imported from one.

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

extension AppDelegate {
    /// The preferences every device shares (plan D31). Layouts, sort orders, Now Playing's presentation, the cache,
    /// Wi-Fi only, the visualizer's frame rate (a display's) and the Mac's sample rate are each device's own.
    static let sharedPreferenceKeys = [
        Accent.key, replayGainKey, mostPlayedPeriodKey,
        PlaybackRules.DefaultsKey.shuffle, PlaybackRules.DefaultsKey.repeatMode, PlaybackRules.DefaultsKey.onReturn,
        PlaybackRules.DefaultsKey.includeSubfolders, PlaybackRules.DefaultsKey.leastPlayedFirst,
        VisualizerStyle.glowKey, VisualizerStyle.oscilloscopeScanlinesKey, VisualizerStyle.waveSizeKey,
        VisualizerStyle.lineWidthKey, VisualizerStyle.barsKey, VisualizerStyle.segmentedKey,
        VisualizerStyle.spectrumScanlinesKey, VisualizerStyle.sensitivityKey,
    ]

    /// Merges other devices' `packages` into the library (none: an export) and returns this device's package, with
    /// what it took.
    func syncDevices(
        with packages: [SyncPackage]
    ) async throws -> (package: SyncPackage, summary: LibraryDatabase.Summary) {
        guard let database = scanner?.database else { throw CocoaError(.fileReadUnknown) }
        let (package, changes) = try await database.sync(with: packages, preferences: sharedPreferences, now: .now)
        await take(changes)
        return (package, changes.summary)
    }

    /// Shows what a sync took: in a sheet over the library on iOS (`RootView`), a window of its own on the Mac.
    func show(_ changes: DevicesChanges) {
        shownChanges = changes
        #if os(macOS)
            NSApp.activate()
            openWindow?(id: MacWindow.changes)
        #endif
    }

    /// The shared preferences as this device has them; those never set aren't shared.
    var sharedPreferences: [String: PreferenceValue] {
        Self.sharedPreferenceKeys.reduce(into: [:]) { values, key in
            values[key] = PreferenceValue(UserDefaults.standard.object(forKey: key))
        }
    }

    /// Sets what another device changed, and reloads what shows it.
    func take(_ changes: LibraryDatabase.SharedChanges) async {
        for (key, value) in changes.preferences {
            switch value {
            case .bool(let bool): UserDefaults.standard.set(bool, forKey: key)
            case .number(let number): UserDefaults.standard.set(number, forKey: key)
            case .string(let string): UserDefaults.standard.set(string, forKey: key)
            }
        }
        if changes.changedAnything { await otherDevicesChanged(changes) }
        if let queue = changes.queue { await take(queue) }
    }

    /// What another device played later than anything here: the player takes it if nothing plays (plan D31).
    private func take(_ queue: LibraryDatabase.TakenQueue) async {
        guard let player, let database = scanner?.database else { return }
        let rules = (try? database.savedPlaylist(for: queue.source))?.rules ?? .appDefaults
        guard
            let trackIDs = try? await database.trackIDs(of: queue.source, includeSubfolders: rules.includeSubfolders)
        else { return }
        player.take(queue.state, of: queue.source, playedAt: queue.playedAt, trackIDs: trackIDs)
    }

    /// Whether a push is iCloud's, for another device's package.
    nonisolated static func isDevicesPush(_ userInfo: [AnyHashable: Any]) -> Bool {
        CKNotification(fromRemoteNotificationDictionary: userInfo)?.subscriptionID == CloudPackages.subscriptionID
    }

    /// Where other devices sync through, if chosen: iCloud, or a server that's still a WebDAV server here.
    func devicesServer() async throws -> (any DevicePackages)? {
        guard let shared = UserDefaults.standard.string(forKey: Self.devicesThroughKey), !shared.isEmpty else {
            return nil
        }
        if shared == Self.iCloud {
            let cloud = CloudPackages()
            // Once a launch: the zone and the subscription for pushes, which stay, may be gone with the user's data.
            if !cloudSubscribed {
                try await cloud.subscribe()
                cloudSubscribed = true
            }
            return cloud
        }
        guard let downloads = downloadSession,
            let source = try await scanner?.database.sources().first(where: {
                $0.sharedID == shared && $0.kind == .webdav
            }),
            let url = source.url
        else { throw DevicesError.serverGone }
        return WebDAVPackages(
            server: WebDAVSource(
                root: url, user: source.user, password: try Self.password(of: source), wifiOnly: false,
                downloads: downloads))
    }

    /// Imports the package at `url`, picked in Files or opened from elsewhere (AirDrop, Finder), and shows what it took.
    func importPackage(at url: URL) async throws {
        // Read and unzipped off the main actor: with every device's plays, it may take a moment.
        let package = try await Task.detached {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            return try SyncPackage(data: Data(contentsOf: url))
        }.value
        show(DevicesChanges(summary: try await syncDevices(with: [package]).summary))
    }
}

/// What a sync with other devices took; when, for an automatic one (Last Sync), and none for an import.
struct DevicesChanges: Equatable {
    var summary: LibraryDatabase.Summary
    var date: Date?
}

enum DevicesError: Error {
    /// The server chosen to sync devices through was removed.
    case serverGone
}

extension PreferenceValue {
    /// A `UserDefaults` value as shared; nil for one never set, or of a kind not shared.
    init?(_ object: Any?) {
        switch object {
        case let number as NSNumber where CFGetTypeID(number) == CFBooleanGetTypeID(): self = .bool(number.boolValue)
        case let number as NSNumber: self = .number(number.doubleValue)
        case let string as String: self = .string(string)
        default: return nil
        }
    }
}

/// Export and Import, in Settings › Sync.
struct OtherDevicesSection: View {
    @Environment(AppDelegate.self) private var app
    @State private var exported: SalemPackageFile?
    @State private var importing = false
    @State private var failure: String?
    @AppStorage(AppDelegate.devicesThroughKey) private var through = ""
    /// The WebDAV servers: a Subsonic one has no files of its own to leave packages in.
    @State private var servers: [Source] = []

    private func lastSync(_ date: Date) -> some View {
        LabeledContent("Last Sync") { Text(date, format: .relative(presentation: .named)) }
    }

    var body: some View {
        Section {
            Picker("Sync Through", selection: $through) {
                Text("Off").tag("")
                Text(verbatim: "iCloud").tag(AppDelegate.iCloud)
                ForEach(servers, id: \.sharedID) { Text($0.name).tag($0.sharedID) }
            }
            .onChange(of: through) { app.syncOtherDevices() }
            if !through.isEmpty {
                HStack {
                    Button("Sync Now") { app.syncOtherDevices() }.disabled(app.isSyncingDevices)
                    if app.isSyncingDevices {
                        Spacer()
                        ProgressView().controlSize(.small)
                    }
                }
                if let failure = app.devicesFailure {
                    LabeledContent("Last Sync") { Text(failure).foregroundStyle(.red) }
                } else if let date = app.devicesSyncedAt {
                    // What the latest sync that took something took opens from here.
                    #if os(iOS)
                        if let changes = app.devicesChanges {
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
                            if let changes = app.devicesChanges {
                                Button("Show Changes\u{2026}") { app.show(changes) }
                            }
                        }
                    #endif
                }
            }
            Button("Export Library…") {
                Task {
                    do {
                        let package = try await app.syncDevices(with: []).package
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
            servers = ((try? await app.scanner?.database.sources()) ?? []).filter { $0.kind == .webdav }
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
                    try await app.importPackage(at: try result.get())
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
    var defaultsKey: String { "devices.sync.\(rawValue)" }
    /// Every kind syncs unless turned off, but Now Playing: off unless turned on (D31).
    var syncsByDefault: Bool { self != .playback }

    /// The kinds this device syncs with others.
    static var synced: Set<SharedKind> {
        Set(allCases.filter { UserDefaults.standard.object(forKey: $0.defaultsKey) as? Bool ?? $0.syncsByDefault })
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
    @AppStorage(AppDelegate.devicesThroughKey) private var through = ""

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
    @Environment(AppDelegate.self) private var app

    init(kind: SharedKind) {
        self.kind = kind
        _isOn = AppStorage(wrappedValue: kind.syncsByDefault, kind.defaultsKey)
    }

    var body: some View {
        // Turned on, it merges at once.
        Toggle(kind.title, isOn: $isOn).onChange(of: isOn) { app.syncOtherDevices() }
    }
}
