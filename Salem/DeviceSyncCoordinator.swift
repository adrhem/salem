import CloudKit
import OSLog
import Observation
import SalemCore
import SalemLibrary
import SalemPlayback
import SalemSourceHTTP
import SalemSourceWebDAV
import SalemSync
import SwiftUI

/// Coordinates sync between the user's devices (plan D31): iCloud, a WebDAV server, or `.salem` packages exported and
/// imported by hand.
@MainActor @Observable
final class DeviceSyncCoordinator {
    /// Sync Through's value for iCloud; any other is a server's shared ID.
    static let iCloud = "icloud"

    /// When the last sync with other devices ended, and why the last one failed since.
    var syncedAt: Date?
    var failure: String?
    /// The latest sync with other devices that took something: Last Sync opens it. Kept while the app runs.
    var changes: DevicesChanges?
    /// What an import took, or Last Sync's, showing: in a sheet on iOS, a window on the Mac.
    var shownChanges: DevicesChanges?
    /// Whether a sync with other devices is running, not a send: Sync Now shows it.
    private(set) var isSyncing = false

    /// Whether this launch made sure iCloud has the devices' zone and the subscription for pushes.
    @ObservationIgnored private var cloudSubscribed = false
    @ObservationIgnored private var activeSync: Task<Void, Never>?
    /// What was asked for while a sync or send ran (its `sendOnly`): it goes after, so neither the last change here nor
    /// another device's (a push, Sync Now) is left behind. A sync covers a send.
    @ObservationIgnored private var askedAgain: Bool?
    @ObservationIgnored private var isSynthetic = false
    @ObservationIgnored private var database: () -> LibraryDatabase? = { nil }
    @ObservationIgnored private var downloads: () -> DownloadSession? = { nil }
    @ObservationIgnored private var player: () -> PlaybackController? = { nil }
    @ObservationIgnored private var playableTrackIDs: (PlaylistSource) async -> [TrackID]? = { _ in nil }
    @ObservationIgnored private var onChanges: (LibraryDatabase.SharedChanges) async -> Void = { _ in }
    @ObservationIgnored private var openChangesWindow: () -> Void = {}
    @ObservationIgnored private let log = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "Salem", category: "devices")

    func configure(
        isSynthetic: Bool,
        database: @escaping () -> LibraryDatabase?,
        downloads: @escaping () -> DownloadSession?,
        player: @escaping () -> PlaybackController?,
        playableTrackIDs: @escaping (PlaylistSource) async -> [TrackID]?,
        onChanges: @escaping (LibraryDatabase.SharedChanges) async -> Void,
        openChangesWindow: @escaping () -> Void
    ) {
        self.isSynthetic = isSynthetic
        self.database = database
        self.downloads = downloads
        self.player = player
        self.playableTrackIDs = playableTrackIDs
        self.onChanges = onChanges
        self.openChangesWindow = openChangesWindow
    }

    /// Syncs with other devices through the server chosen, if any: on launch, on each return to the foreground and on
    /// leaving it, so a change made here waits there for the next device opened. One at a time. `sendOnly` leaves this
    /// device's package without reading the others': what a track change or a pause sends while Now Playing syncs.
    ///
    /// ponytail: not a few seconds after each change, as D31 says; on leaving the app is enough while it's foreground
    /// to foreground. Debounce the library's changes if two devices open at once show stale.
    func sync(sendOnly: Bool = false) {
        guard !isSynthetic else { return }
        guard activeSync == nil else {
            askedAgain = (askedAgain ?? true) && sendOnly
            return
        }
        let time = BackgroundTime("Devices sync", onExpiry: {})
        isSyncing = !sendOnly
        activeSync = Task {
            defer {
                time.end()
                (activeSync, isSyncing) = (nil, false)
                if let sendOnly = askedAgain {
                    askedAgain = nil
                    sync(sendOnly: sendOnly)
                }
            }
            do {
                guard let place = try await devicesServer(), let database = database() else { return }
                if sendOnly {
                    try await database.send(
                        through: place, preferences: sharedPreferences, now: .now, kinds: SharedKind.synced)
                    (syncedAt, failure) = (.now, nil)
                    return
                }
                let incoming = try await database.sync(
                    through: place, preferences: sharedPreferences, now: .now, kinds: SharedKind.synced)
                await take(incoming)
                (syncedAt, failure) = (.now, nil)
                if !incoming.summary.isEmpty { changes = DevicesChanges(summary: incoming.summary, date: .now) }
            } catch {
                failure = message(for: error)
                log.error("Devices sync: \(error)")
            }
        }
    }

    /// Waits for any running (and queued follow-up) sync to finish: used by iOS background push notifications.
    func waitForSync() async {
        while let running = activeSync { await running.value }
    }

    /// Sends what plays to other devices at each track change and pause, while Now Playing syncs (plan D31): the
    /// next device opened carries on from there.
    func sendPlaying(_ player: PlaybackController) {
        Task { [weak self] in
            var last: (track: TrackID?, playing: Bool)?
            for await (track, playing) in Observations({ (player.queue?.current, player.isPlaying) }) {
                defer { last = (track, playing) }
                guard let last, track != last.track || last.playing && !playing,
                    SharedKind.synced.contains(.playback)
                else { continue }
                self?.sync(sendOnly: true)
            }
        }
    }

    /// Merges other devices' `packages` into the library (none: an export) and returns this device's package, with
    /// what it took.
    func syncDevices(
        with packages: [SyncPackage]
    ) async throws -> (package: SyncPackage, summary: LibraryDatabase.Summary) {
        guard let database = database() else { throw CocoaError(.fileReadUnknown) }
        let (package, incoming) = try await database.sync(with: packages, preferences: sharedPreferences, now: .now)
        await take(incoming)
        return (package, incoming.summary)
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

    /// Shows what a sync took: in a sheet over the library on iOS (`RootView`), a window of its own on the Mac.
    func show(_ changes: DevicesChanges) {
        shownChanges = changes
        openChangesWindow()
    }

    /// Whether a push is iCloud's, for another device's package.
    nonisolated static func isDevicesPush(_ userInfo: [AnyHashable: Any]) -> Bool {
        CKNotification(fromRemoteNotificationDictionary: userInfo)?.subscriptionID == CloudPackages.subscriptionID
    }

    /// The shared preferences as this device has them; those never set aren't shared.
    private var sharedPreferences: [String: PreferenceValue] {
        Preference.sharedKeys.reduce(into: [:]) { values, key in
            values[key] = PreferenceValue(UserDefaults.salem.object(forKey: key))
        }
    }

    /// Sets what another device changed, and reloads what shows it.
    private func take(_ changes: LibraryDatabase.SharedChanges) async {
        for (key, value) in changes.preferences {
            switch value {
            case .bool(let bool): UserDefaults.salem.set(bool, forKey: key)
            case .number(let number): UserDefaults.salem.set(number, forKey: key)
            case .string(let string): UserDefaults.salem.set(string, forKey: key)
            }
        }
        if changes.changedAnything { await onChanges(changes) }
        if let queue = changes.queue { await take(queue) }
    }

    /// What another device played later than anything here: the player takes it if nothing plays (plan D31).
    private func take(_ queue: LibraryDatabase.TakenQueue) async {
        guard let player = player(), let trackIDs = await playableTrackIDs(queue.source) else { return }
        player.take(queue.state, of: queue.source, playedAt: queue.playedAt, trackIDs: trackIDs)
    }

    /// Where other devices sync through, if chosen: iCloud, or a server that's still a WebDAV server here.
    private func devicesServer() async throws -> (any DevicePackages)? {
        guard let shared = UserDefaults.salem.string(for: .devicesThrough), !shared.isEmpty else {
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
        guard let downloads = downloads(),
            let source = try await database()?.sources().first(where: {
                $0.sharedID == shared && $0.kind == .webdav
            }),
            let url = source.url
        else { throw DevicesError.serverGone }
        return WebDAVPackages(
            server: WebDAVSource(
                root: url, user: source.user, password: try ServerStore.password(of: source), wifiOnly: false,
                downloads: downloads))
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
