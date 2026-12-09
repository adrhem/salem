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

    /// Merges other devices' `packages` into the library (none: an export) and returns this device's package.
    func syncDevices(with packages: [SyncPackage]) async throws -> SyncPackage {
        guard let database = scanner?.database else { throw CocoaError(.fileReadUnknown) }
        let (package, changes) = try await database.sync(with: packages, preferences: sharedPreferences, now: .now)
        await take(changes)
        return package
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
    }

    /// The server other devices sync through, if one was chosen and it's still a WebDAV server here.
    func devicesServer() async throws -> WebDAVPackages? {
        guard let shared = UserDefaults.standard.string(forKey: Self.devicesThroughKey), !shared.isEmpty else {
            return nil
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

    /// Imports the package at `url`, picked in Files or opened from elsewhere (AirDrop, Finder).
    func importPackage(at url: URL) async throws {
        // Read and unzipped off the main actor: with every device's plays, it may take a moment.
        let package = try await Task.detached {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            return try SyncPackage(data: Data(contentsOf: url))
        }.value
        _ = try await syncDevices(with: [package])
    }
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

    var body: some View {
        Section {
            Picker("Sync Through", selection: $through) {
                Text("Off").tag("")
                ForEach(servers, id: \.sharedID) { Text($0.name).tag($0.sharedID) }
            }
            .onChange(of: through) { app.syncOtherDevices() }
            if !through.isEmpty {
                if let failure = app.devicesFailure {
                    LabeledContent("Last Sync") { Text(failure).foregroundStyle(.red) }
                } else if let date = app.devicesSyncedAt {
                    LabeledContent("Last Sync") { Text(date, format: .relative(presentation: .named)) }
                }
            }
            Button("Export Library…") {
                Task {
                    do {
                        let package = try await app.syncDevices(with: [])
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
