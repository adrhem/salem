import Foundation
import SalemCore
import SalemLibrary

/// A `.salem` package (plan D31): a zip of JSON parts, as a `.docx` is. `manifest.json` names the format, the device
/// that wrote it and when; each kind of shared data is a part of its own. A reader refuses a newer format and skips a
/// part it doesn't know, so a newer version can add parts.
public struct SyncPackage: Equatable, Sendable {
    public static let format = 1
    public static let fileExtension = "salem"

    public enum Failure: Error, Equatable {
        /// Not a package: another kind of file, or a damaged one.
        case unreadable
        /// Written by a newer Salem.
        case newerFormat
    }

    public var device: UUID
    public var date: Date
    public var state: SharedState

    public init(device: UUID, date: Date, state: SharedState) {
        self.device = device
        self.date = date
        self.state = state
    }

    struct Manifest: Codable {
        var format: Int
        var device: UUID
        var date: Date
        var parts: [String]
    }

    /// The package as a file.
    public func data() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let parts: [(path: String, data: Data)] = [
            ("sources.json", try encoder.encode(state.sources)),
            ("playlists.json", try encoder.encode(state.playlists)),
            ("hiddenFromAlbums.json", try encoder.encode(state.hiddenFromAlbums)),
            ("preferences.json", try encoder.encode(state.preferences)),
            ("plays.json", try encoder.encode(state.plays)),
        ]
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        encoder.dateEncodingStrategy = .iso8601
        let manifest = Manifest(format: Self.format, device: device, date: date, parts: parts.map(\.path))
        return ZipArchive.archive([("manifest.json", try encoder.encode(manifest))] + parts)
    }

    public init(data: Data) throws(Failure) {
        guard let files = try? ZipArchive.files(in: data), let manifestData = files["manifest.json"] else {
            throw .unreadable
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let manifest = try? decoder.decode(Manifest.self, from: manifestData) else { throw .unreadable }
        guard manifest.format <= Self.format else { throw .newerFormat }
        func part<Value: Decodable>(_ name: String, _ empty: Value) throws(Failure) -> Value {
            guard let data = files[name] else { return empty }
            do { return try JSONDecoder().decode(Value.self, from: data) } catch { throw .unreadable }
        }
        var state = SharedState()
        state.sources = try part("sources.json", state.sources)
        state.playlists = try part("playlists.json", state.playlists)
        state.hiddenFromAlbums = try part("hiddenFromAlbums.json", state.hiddenFromAlbums)
        state.preferences = try part("preferences.json", state.preferences)
        state.plays = try part("plays.json", state.plays)
        self.init(device: manifest.device, date: manifest.date, state: state)
    }
}

extension LibraryDatabase {
    /// Syncs this library with other devices' packages (plan D31): notes the shared `preferences` as they are here,
    /// merges every package in, and returns this device's package, which holds everything it knows now, with the
    /// preferences another device changed, for the app to set. With no packages, it's an export.
    public func sync(
        with packages: [SyncPackage], preferences: [String: PreferenceValue], now: Date
    ) async throws -> (package: SyncPackage, preferences: [String: PreferenceValue]) {
        try await notePreferences(preferences, now: now)
        let merged = packages.reduce(try await sharedState(now: now)) { $0.merging($1.state) }
        let changed = try await apply(merged, now: now)
        return (SyncPackage(device: try await deviceID(), date: now, state: try await sharedState(now: now)), changed)
    }
}
