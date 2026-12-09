import SalemCore
import SalemPlayback
import SwiftUI

/// The Mac's extra windows (plan D30), opened from the Window menu.
enum MacWindow {
    static let miniPlayer = "miniPlayer"
    static let visualizer = "visualizer"
    /// Whether the mini player floats above every window, remembered (D15).
    static let floatsKey = "miniPlayer.floats"
}

/// A small window of its own, in the spirit of the desktop players that lived above everything else: the cover or the
/// visualizer, the track, its position and the playback controls. Our own design (plan D24).
struct MiniPlayerWindow: View {
    @Environment(AppDelegate.self) private var app
    @AppStorage(MacWindow.floatsKey) private var floats = true
    @AppStorage(Accent.key) private var accent = Accent.red

    var body: some View {
        HStack(spacing: 12) {
            if let player = app.player, let id = player.queue?.current, let track = app.track(id) {
                NowPlayingArtwork(track: track, isPlaying: player.isPlaying, picksPage: false)
                    .frame(width: 96, height: 96)
                    .clipShape(.rect(cornerRadius: 8))
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title ?? String(localized: "Untitled")).font(.headline)
                    Text(track.artist ?? " ").foregroundStyle(.secondary)
                    ProgressBar(player: player, duration: track.duration, compact: true) { EmptyView() }
                    HStack {
                        ShuffleButton(player: player)
                        Spacer()
                        Button("Previous", systemImage: "backward.fill") { player.previous() }
                        PlayPauseButton(player: player).font(.title2)
                        Button("Next", systemImage: "forward.fill") { player.next() }
                        Spacer()
                        RepeatButton(player: player)
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .tint(.primary)
                }
                .lineLimit(1)
            } else {
                Label("Nothing playing", systemImage: "music.note")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(12)
        .frame(width: 400, height: 120)
        .overlay(alignment: .topTrailing) {
            Toggle("Float on Top", systemImage: floats ? "pin.fill" : "pin", isOn: $floats)
                .toggleStyle(.button)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(floats ? AnyShapeStyle(accent.color) : AnyShapeStyle(.secondary))
                .padding(6)
        }
        .tint(accent.color)
    }
}

/// The visualizer alone, as large as its window, full screen on a second display if wanted: the oscilloscope or the
/// spectrum picked in its context menu, with the track at the bottom. Reduce Motion and AirPlay show the cover, as
/// Now Playing does (plan D24).
struct VisualizerWindow: View {
    @Environment(AppDelegate.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage("visualizer.window.page") private var page = NowPlayingArtwork.Page.oscilloscope
    @AppStorage(Accent.key) private var accent = Accent.red

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Color.black
            if let engine = app.engine, let player = app.player {
                Group {
                    if reduceMotion || engine.isOnAirPlay {
                        Cover(url: player.queue?.current.flatMap(app.track).flatMap { app.coverURL(of: $0) })
                    } else if page == .spectrum {
                        SpectrumAnalyzer(engine: engine, isPlaying: player.isPlaying)
                    } else {
                        Oscilloscope(engine: engine, isPlaying: player.isPlaying)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                if let track = player.queue?.current.flatMap(app.track) {
                    VStack(alignment: .leading) {
                        Text(track.title ?? String(localized: "Untitled")).font(.headline)
                        Text([track.artist, track.format?.quality].compactMap(\.self).joined(separator: " · "))
                            .foregroundStyle(.secondary)
                    }
                    .foregroundStyle(.white)
                    .padding()
                }
            }
        }
        .frame(minWidth: 320, minHeight: 240)
        .contextMenu {
            Picker("Show", selection: $page) {
                Label("Oscilloscope", systemImage: "waveform.path").tag(NowPlayingArtwork.Page.oscilloscope)
                Label("Spectrum", systemImage: "chart.bar.fill").tag(NowPlayingArtwork.Page.spectrum)
            }
            .pickerStyle(.inline)
        }
        .tint(accent.color)
    }
}
