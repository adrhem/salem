import SalemCore
import SalemLibrary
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
        let defaults = UserDefaults.standard
        let preferences = Self.sharedPreferenceKeys.reduce(into: [String: PreferenceValue]()) { values, key in
            values[key] = PreferenceValue(defaults.object(forKey: key))
        }
        let (package, changes) = try await database.sync(with: packages, preferences: preferences, now: .now)
        for (key, value) in changes.preferences {
            switch value {
            case .bool(let bool): defaults.set(bool, forKey: key)
            case .number(let number): defaults.set(number, forKey: key)
            case .string(let string): defaults.set(string, forKey: key)
            }
        }
        if !packages.isEmpty { await otherDevicesChanged(changes) }
        return package
    }

    /// Imports the package at `url`, picked in Files or opened from elsewhere (AirDrop, Finder).
    func importPackage(at url: URL) async throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        _ = try await syncDevices(with: [try SyncPackage(data: Data(contentsOf: url))])
    }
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

    var body: some View {
        Section {
            Button("Export Library…") {
                Task {
                    do {
                        exported = SalemPackageFile(data: try await app.syncDevices(with: []).data())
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
