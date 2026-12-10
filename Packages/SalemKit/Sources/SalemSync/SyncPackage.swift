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

    /// The parts this version reads; others are skipped unread.
    static let partNames: Set<String> = [
        "sources.json", "playlists.json", "hiddenFromAlbums.json", "preferences.json", "plays.json", "servers.json",
        "queues.json",
    ]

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
            // Every server's identity, even while servers don't sync: older readers skip it.
            ("servers.json", try encoder.encode(state.identities)),
            ("queues.json", try encoder.encode(state.queues)),
        ]
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        encoder.dateEncodingStrategy = .iso8601
        let manifest = Manifest(format: Self.format, device: device, date: date, parts: parts.map(\.path))
        return ZipArchive.archive([("manifest.json", try encoder.encode(manifest))] + parts)
    }

    public init(data: Data) throws(Failure) {
        guard let files = try? ZipArchive.files(in: data, named: Self.partNames.union(["manifest.json"])),
            let manifestData = files["manifest.json"]
        else {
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
        state.identities = try part("servers.json", state.identities)
        state.queues = try part("queues.json", state.queues)
        self.init(device: manifest.device, date: manifest.date, state: state)
    }
}

extension LibraryDatabase {
    /// Syncs this library with other devices' packages (plan D31): notes the shared `preferences` as they are here,
    /// merges every package in, and returns this device's package, which holds everything it knows now, with what
    /// the app has left to do. With no packages, it's an export. Only the `kinds` this device syncs are taken from the
    /// packages and put in its own; a file (Export, Import) carries every kind.
    public func sync(
        with packages: [SyncPackage], preferences: [String: PreferenceValue], now: Date,
        kinds: Set<SharedKind> = Set(SharedKind.allCases)
    ) async throws -> (package: SyncPackage, changes: SharedChanges) {
        try await notePreferences(preferences, now: now)
        let others = packages.reduce(SharedState()) { $0.merging($1.state.keeping(kinds)) }
        let changed = try await apply(try await sharedState(now: now).merging(others), from: others, now: now)
        let package = SyncPackage(
            device: try await deviceID(), date: now, state: try await sharedState(now: now).keeping(kinds))
        return (package, changed)
    }
}

extension LibraryDatabase {
    /// Syncs with the other devices' packages in `place` and leaves this device's there (plan D31). A package from a
    /// newer Salem stops it, so nothing it shares is lost by a device that can't read it; a damaged one is skipped, so
    /// it doesn't stop every device until someone deletes it.
    ///
    /// ponytail: every package is read and this one written each time; they're small. Skip those unchanged (their
    /// ETag) if a library's plays make them big.
    public func sync(
        through place: some DevicePackages, preferences: [String: PreferenceValue], now: Date,
        kinds: Set<SharedKind> = Set(SharedKind.allCases)
    ) async throws -> SharedChanges {
        let device = try await deviceID()
        var others: [SyncPackage] = []
        var mine: SharedState?
        for (id, data) in try await place.read() {
            do {
                let package = try SyncPackage(data: data)
                if id == device { mine = package.state } else { others.append(package) }
            } catch .unreadable {
                continue
            }
        }
        let (package, changes) = try await sync(with: others, preferences: preferences, now: now, kinds: kinds)
        // The same as this device left it: not written again, so the others aren't told to sync for nothing (iCloud's
        // pushes), nor this one by its own write. Nor for its queue's second, which moves at each save while it plays:
        // its track changes and pauses go out through `send`, and two devices would push each other for as long as
        // one plays.
        if Self.settled(package.state, of: device) != mine.map({ Self.settled($0, of: device) }) {
            try await place.write(try package.data(), of: device)
        }
        return changes
    }

    /// `state` without what moves on its own while `device` plays: its queue's second, and when it was saved.
    private static func settled(_ state: SharedState, of device: UUID) -> SharedState {
        var state = state
        state.queues[device.uuidString]?.value?.elapsed = 0
        state.queues[device.uuidString]?.stamp.date = .distantPast
        return state
    }

    /// Leaves this device's package in `place` without reading the others': what a track change or a pause sends.
    public func send(
        through place: some DevicePackages, preferences: [String: PreferenceValue], now: Date,
        kinds: Set<SharedKind> = Set(SharedKind.allCases)
    ) async throws {
        try await notePreferences(preferences, now: now)
        let package = SyncPackage(
            device: try await deviceID(), date: now, state: try await sharedState(now: now).keeping(kinds))
        try await place.write(try package.data(), of: package.device)
    }
}
