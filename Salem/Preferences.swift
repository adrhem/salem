import Foundation
import SalemCore
import SwiftUI

/// Every `UserDefaults` key the app reads or writes (plan D15), in one place so no key is duplicated across views and
/// every new setting must declare whether it syncs between devices (plan D31).
///
/// Key raw values are persisted on user devices and inside `.salem` packages: never rename an existing case's raw value.
enum Preference: String, CaseIterable {
    // MARK: - Synced between devices (plan D31)
    case accentColor = "accentColor"
    case replayGain = "playback.replayGain"
    case mostPlayedPeriod = "mostPlayed.period"
    case defaultShuffle = "defaultShuffle"
    case defaultRepeatMode = "defaultRepeatMode"
    case defaultOnReturn = "defaultOnReturn"
    case defaultIncludeSubfolders = "defaultIncludeSubfolders"
    case defaultLeastPlayedFirst = "defaultLeastPlayedFirst"
    case visualizerGlow = "visualizer.oscilloscope.glow"
    case visualizerOscilloscopeScanlines = "visualizer.oscilloscope.scanlines"
    case visualizerWaveSize = "visualizer.waveSize"
    case visualizerLineWidth = "visualizer.lineWidth"
    case visualizerBars = "visualizer.bars"
    case visualizerSegmented = "visualizer.segmented"
    case visualizerSpectrumScanlines = "visualizer.spectrum.scanlines"
    case visualizerSensitivity = "visualizer.sensitivity"

    // MARK: - Device-local (plan D15)
    case downloadedOnly = "library.downloadedOnly"
    case pausedSources = "sync.paused"
    case wifiOnly = "sync.wifiOnly"
    case cacheSizeGB = "sync.cacheGB"
    case devicesThrough = "devices.through"
    case matchSampleRate = "playback.matchSampleRate"
    case outputDevice = "playback.outputDevice"
    case visualizerFrameRate = "visualizer.frameRate"
    case visualizerWindowPage = "visualizer.window.page"
    case iconArt = "appearance.iconArt"
    case iconBackground = "appearance.iconBackground"
    case allIconArt = "appearance.allIconArt"
    case librarySection = "librarySection"
    case playlistsLayout = "layout.playlists"
    case artistsLayout = "layout.artists"
    case albumsLayout = "layout.albums"
    case foldersLayout = "layout.folders"
    case albumOrder = "order.albums"
    case artistOrder = "order.artists"
    case folderOrder = "order.folders"
    case gridCoverWidth = "grid.coverWidth"
    case sidebarPlaylistOrder = "sidebar.playlistOrder"
    case nowPlayingFullScreen = "nowPlaying.fullScreen"
    case nowPlayingPanel = "nowPlaying.panel"
    case nowPlayingPage = "nowPlaying.page"
    case trackTableColumns = "trackTable.columns"
    case miniPlayerFloats = "miniPlayer.floats"
    case showsInMenuBar = "menuBar.shows"
    case settingsTab = "settings.tab"

    /// Whether this setting syncs with other devices (plan D31). Layouts, sort orders, Now Playing's presentation,
    /// the cache, Wi-Fi only, the visualizer's frame rate (a display's), the app icon and the Mac's sample rate /
    /// output device are each device's own.
    var isShared: Bool {
        switch self {
        case .accentColor, .replayGain, .mostPlayedPeriod,
            .defaultShuffle, .defaultRepeatMode, .defaultOnReturn, .defaultIncludeSubfolders, .defaultLeastPlayedFirst,
            .visualizerGlow, .visualizerOscilloscopeScanlines, .visualizerWaveSize, .visualizerLineWidth,
            .visualizerBars, .visualizerSegmented, .visualizerSpectrumScanlines, .visualizerSensitivity:
            true
        case .downloadedOnly, .pausedSources, .wifiOnly, .cacheSizeGB, .devicesThrough,
            .matchSampleRate, .outputDevice, .visualizerFrameRate, .visualizerWindowPage,
            .iconArt, .iconBackground, .allIconArt, .librarySection,
            .playlistsLayout, .artistsLayout, .albumsLayout, .foldersLayout,
            .albumOrder, .artistOrder, .folderOrder, .gridCoverWidth, .sidebarPlaylistOrder,
            .nowPlayingFullScreen, .nowPlayingPanel, .nowPlayingPage, .trackTableColumns,
            .miniPlayerFloats, .showsInMenuBar, .settingsTab:
            false
        }
    }

    /// The `UserDefaults` keys shared between devices (plan D31).
    static let sharedKeys = allCases.filter(\.isShared).map(\.rawValue)

    /// Per-kind device sync toggle key (Settings › Sync; device-local).
    static func syncs(_ kind: SharedKind) -> String { "devices.sync.\(kind.rawValue)" }
}

extension UserDefaults {
    /// Salem's settings: a profile's own (`AppDelegate.profile`), else the app's. Views get it through
    /// `.defaultAppStorage`, scenes and commands through `@AppStorage(store:)`.
    nonisolated(unsafe) static let salem =  // UserDefaults is thread-safe, not marked Sendable
        AppDelegate.profile.flatMap { UserDefaults(suiteName: "\(Bundle.main.bundleIdentifier ?? "salem").\($0)") }
        ?? .standard

    func bool(for key: Preference, default fallback: Bool = false) -> Bool {
        object(forKey: key.rawValue) as? Bool ?? fallback
    }

    func integer(for key: Preference, default fallback: Int) -> Int {
        object(forKey: key.rawValue) as? Int ?? fallback
    }

    func string(for key: Preference) -> String? {
        string(forKey: key.rawValue)
    }

    func array(for key: Preference) -> [Any]? {
        array(forKey: key.rawValue)
    }

    func set(_ value: Any?, for key: Preference) {
        set(value, forKey: key.rawValue)
    }
}

extension AppStorage where Value == Bool {
    init(wrappedValue: Bool, _ preference: Preference, store: UserDefaults? = nil) {
        self.init(wrappedValue: wrappedValue, preference.rawValue, store: store)
    }
}

extension AppStorage where Value == Int {
    init(wrappedValue: Int, _ preference: Preference, store: UserDefaults? = nil) {
        self.init(wrappedValue: wrappedValue, preference.rawValue, store: store)
    }
}

extension AppStorage where Value == Double {
    init(wrappedValue: Double, _ preference: Preference, store: UserDefaults? = nil) {
        self.init(wrappedValue: wrappedValue, preference.rawValue, store: store)
    }
}

extension AppStorage where Value == String {
    init(wrappedValue: String, _ preference: Preference, store: UserDefaults? = nil) {
        self.init(wrappedValue: wrappedValue, preference.rawValue, store: store)
    }
}

extension AppStorage where Value == Data {
    init(wrappedValue: Data, _ preference: Preference, store: UserDefaults? = nil) {
        self.init(wrappedValue: wrappedValue, preference.rawValue, store: store)
    }
}

extension AppStorage where Value: RawRepresentable, Value.RawValue == String {
    init(wrappedValue: Value, _ preference: Preference, store: UserDefaults? = nil) {
        self.init(wrappedValue: wrappedValue, preference.rawValue, store: store)
    }
}
