import SalemCore
import SalemLibrary
import SalemPlayback
import SwiftUI

/// The Mac's player, in the window's toolbar as in Music (plan D30): the playback controls, the current track with
/// its position and format, the output device and AirPlay. Always in sight, so the window has no bar at the bottom for what plays.
struct PlayerToolbar: ToolbarContent {
    let player: PlaybackController
    @AppStorage(Accent.key) private var accent = Accent.red
    @AppStorage(AppDelegate.devicesThroughKey) private var devicesThrough = ""

    var body: some ToolbarContent {
        let idle = player.queue?.current == nil
        ToolbarItemGroup(placement: .navigation) {
            ShuffleButton(player: player).disabled(idle)
            Button("Previous", systemImage: "backward.fill") { player.previous() }.disabled(idle)
            PlayPauseButton(player: player).disabled(idle)
            Button("Next", systemImage: "forward.fill") { player.next() }.disabled(idle)
            RepeatButton(player: player).disabled(idle)
        }
        // At the leading edge too: under a sidebar, the principal and trailing places drop or overflow a view this wide
        // whatever the window's width.
        ToolbarItem(placement: .navigation) {
            TrackDisplay(player: player)
        }
        .sharedBackgroundVisibility(.hidden)  // a display, not a button among the controls
        ToolbarItem(placement: .navigation) {
            OutputDeviceMenu()
        }
        ToolbarItem(placement: .navigation) {
            AirPlayButton(activeTint: accent.color).frame(width: 28, height: 28)
        }
        if !devicesThrough.isEmpty {
            ToolbarItemGroup(placement: .navigation) { SyncDevicesButton() }
        }
    }
}

/// Sync Other Devices (plan D31), at once: spinning while it syncs, its help saying when it last did or why it failed.
/// Syncing the library from Sources stays ⌘R.
private struct SyncDevicesButton: View {
    @Environment(AppDelegate.self) private var app

    var body: some View {
        Button {
            app.syncOtherDevices()
        } label: {
            Label("Sync Other Devices", systemImage: "arrow.triangle.2.circlepath")
                .symbolEffect(.rotate, options: .repeat(.continuous), isActive: app.isSyncingDevices)
        }
        .help(help)
    }

    private var help: String {
        if let failure = app.devicesFailure { return failure }
        guard let date = app.devicesSyncedAt else { return String(localized: "Sync Other Devices") }
        return String(localized: "Last Sync: \(date.formatted(.relative(presentation: .named)))")
    }
}

/// The device the music plays on, apart from the system's sounds (plan D30): the system's output, or one picked here.
private struct OutputDeviceMenu: View {
    @Environment(AppDelegate.self) private var app

    var body: some View {
        Menu("Output Device", systemImage: "hifispeaker") {
            option(Text("System Default"), device: nil)
            Divider()
            ForEach(app.outputDevices.all) { option(Text($0.name), device: $0.id) }
        }
        .menuIndicator(.hidden)
        .accessibilityValue(app.outputRoute?.name ?? String(localized: "System Default"))
    }

    /// A device picked and unplugged isn't listed: nothing shows checked until it returns, and System Default forgets it.
    private func option(_ title: Text, device: String?) -> some View {
        Toggle(isOn: Binding(get: { app.outputDevice == device }, set: { if $0 { app.outputDevice = device } })) {
            title
        }
    }
}

/// What plays, beside the controls: the cover, the title and artist, the position and the format.
private struct TrackDisplay: View {
    let player: PlaybackController
    @Environment(AppDelegate.self) private var app
    @AppStorage(AppDelegate.replayGainKey) private var replayGain = true

    var body: some View {
        HStack(spacing: 10) {
            if let id = player.queue?.current, let track = app.track(id) {
                Cover(url: app.coverURL(of: track, thumbnail: true), thumbnail: 34)
                    .frame(width: 34, height: 34)
                    .clipShape(.rect(cornerRadius: 4))
                VStack(spacing: 1) {
                    HStack(spacing: 4) {
                        Text(track.title ?? String(localized: "Untitled")).fontWeight(.semibold)
                        if let artist = track.artist { Text("— \(artist)").foregroundStyle(.secondary) }
                    }
                    .font(.callout)
                    .lineLimit(1)
                    ProgressBar(player: player, duration: track.duration, compact: true) { EmptyView() }
                }
                if let format = track.format {
                    FormatBadge(
                        format: format, track: id,
                        replayGain: replayGain
                            ? ReplayGain(tags: track.tags).summary(player.replayGainMode) : String(localized: "Off"))
                }
            } else {
                Image(systemName: "music.note").foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .accessibilityLabel("Nothing playing")
            }
        }
        .padding(.horizontal, 6)
        // The toolbar gives it its ideal width: room left for a playlist's Rules and ··· beside the inspector.
        .frame(minWidth: 240, idealWidth: 380, maxWidth: 380)
    }
}

/// Now Playing in the window's inspector (plan D30): the cover or the visualizer, then Up Next or the lyrics. The
/// toolbar holds the rest. Closed, nothing here draws.
struct NowPlayingInspector: View {
    @Environment(AppDelegate.self) private var app
    /// The iPad's panel setting: Up Next unless the lyrics were picked.
    @AppStorage("nowPlaying.panel") private var panel = NowPlayingView.Panel.upNext

    var body: some View {
        if let player = app.player, let id = player.queue?.current, let track = app.track(id) {
            VStack(spacing: 12) {
                NowPlayingArtwork(track: track, isPlaying: player.isPlaying)
                    .padding([.horizontal, .top])
                Picker("Show", selection: $panel) {
                    Text("Up Next").tag(NowPlayingView.Panel.upNext)
                    Text("Lyrics").tag(NowPlayingView.Panel.lyrics)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .padding(.horizontal)
                if panel == .lyrics {
                    LyricsView(player: player)
                } else {
                    UpNextView(player: player)
                }
            }
        } else {
            ContentUnavailableView("Nothing playing", systemImage: "music.note")
        }
    }
}
