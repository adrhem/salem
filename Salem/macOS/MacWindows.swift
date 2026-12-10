import AppKit
import SalemCore
import SalemPlayback
import SwiftUI

/// The Mac's extra windows (plan D30), opened from the Window menu.
enum MacWindow {
    /// The library's windows: `SalemApp`'s `WindowGroup`.
    static let main = "main"
    static let miniPlayer = "miniPlayer"
    static let visualizer = "visualizer"
    /// What a sync with other devices took (`AppDelegate.show`).
    static let changes = "changes"
    /// Whether the mini player floats above every window, remembered (D15).
    static let floatsKey = "miniPlayer.floats"
    /// Whether the mini player is in the menu bar too (Settings › Appearance), on unless turned off (D15).
    static let menuBarKey = "menuBar.shows"

    /// Brings a library window to the front, or opens one if all are closed.
    @MainActor static func showMain(_ openWindow: OpenWindowAction) {
        // SwiftUI names a group's windows after its ID: "main-AppWindow-1".
        let windows = NSApp.windows.filter { $0.identifier?.rawValue.hasPrefix(main + "-") == true }
        // From the menu bar's icon, Salem may be behind, or hidden (⌘H): a hidden app's windows aren't visible.
        if NSApp.isHidden { NSApp.unhide(nil) }
        NSApp.activate()
        if let window = windows.first(where: \.isVisible) ?? windows.first(where: \.isMiniaturized) {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        } else {
            openWindow(id: main)
        }
    }

    /// Opens the visualizer and puts it in full screen, once its window is there.
    @MainActor static func showVisualizerFullScreen(_ openWindow: OpenWindowAction) {
        NSApp.activate()
        openWindow(id: visualizer)
        Task {
            for _ in 0..<20 {
                if let window = NSApp.windows.first(where: { $0.identifier?.rawValue == visualizer && $0.isVisible }) {
                    if !window.styleMask.contains(.fullScreen) { window.toggleFullScreen(nil) }
                    return
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }
}

/// In a context menu, the playback menu of the Dock and the menu bar's icon (`AppDelegate.playbackMenu`): Play or
/// Pause, Next and Previous.
struct PlaybackMenuItems: View {
    let player: PlaybackController

    var body: some View {
        PlayPauseButton(player: player)
        Button("Next", systemImage: "forward.fill") { player.next() }
        Button("Previous", systemImage: "backward.fill") { player.previous() }
    }
}

/// Window › Salem (⌘0), as in Music: back to the library from the mini player or the visualizer.
struct MainWindowCommand: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(before: .singleWindowList) {
            Button("Salem") { MacWindow.showMain(openWindow) }.keyboardShortcut("0")
        }
    }
}

/// A small window of its own, in the spirit of the desktop players that lived above everything else: the cover or the
/// visualizer, the track, its position and the playback controls. Our own design (plan D24).
struct MiniPlayerWindow: View {
    /// Whether it offers Float on Top: not in the menu bar.
    var pins = true
    @Environment(AppDelegate.self) private var app
    @Environment(\.openWindow) private var openWindow
    @AppStorage(MacWindow.floatsKey) private var floats = true
    @AppStorage(Accent.key) private var accent = Accent.red

    var body: some View {
        HStack(spacing: 12) {
            if let player = app.player, let id = player.queue?.current, let track = app.track(id) {
                Group {
                    if pins {
                        NowPlayingArtwork(track: track, isPlaying: player.isPlaying, picksPage: false)
                    } else {
                        // The cover only in the menu bar: its panel may not tell a visualizer it closed, which would
                        // keep the audio tap copying (plan D24).
                        Cover(url: app.coverURL(of: track, thumbnail: true))
                    }
                }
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
            if pins { pin }
        }
        .contextMenu {
            if let player = app.player { PlaybackMenuItems(player: player) }
            if pins {
                Divider()
                Toggle("Float on Top", isOn: $floats)
            }
        }
        .onAppear { app.openWindow = openWindow }  // for the menu bar icon's menu, when no library window opened
        .tint(accent.color)
    }

    private var pin: some View {
        Toggle("Float on Top", systemImage: floats ? "pin.fill" : "pin", isOn: $floats)
            .toggleStyle(.button)
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .foregroundStyle(floats ? AnyShapeStyle(accent.color) : AnyShapeStyle(.secondary))
            .padding(6)
    }
}

/// The visualizer alone, as large as its window, full screen on a second display if wanted: the oscilloscope or the
/// spectrum picked in its context menu, with the track at the bottom. Reduce Motion and AirPlay show the cover, as
/// Now Playing does (plan D24). The controls show while the pointer moves, as a movie's do, and hide with it.
struct VisualizerWindow: View {
    @Environment(AppDelegate.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openWindow) private var openWindow
    @AppStorage("visualizer.window.page") private var page = NowPlayingArtwork.Page.oscilloscope
    @AppStorage(Accent.key) private var accent = Accent.red
    @State private var showsControls = false
    @State private var overControls = false
    @State private var showsUpNext = false
    /// Hides the controls once the pointer rests; each move starts it again.
    @State private var hiding: Task<Void, Never>?
    @State private var isFullScreen = false

    var body: some View {
        ZStack(alignment: .bottom) {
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
                HStack(alignment: .bottom) {
                    if let track = player.queue?.current.flatMap(app.track) {
                        VStack(alignment: .leading) {
                            Text(track.title ?? String(localized: "Untitled")).font(.headline)
                            Text([track.artist, track.format?.quality].compactMap(\.self).joined(separator: " · "))
                                .foregroundStyle(.secondary)
                        }
                        .lineLimit(1)
                        .foregroundStyle(.white)
                    }
                    Spacer()
                    controls(player).opacity(showsControls ? 1 : 0)
                }
                .padding()
            }
        }
        .frame(minWidth: 320, minHeight: 240)
        .onContinuousHover { phase in
            switch phase {
            case .active: reveal()
            case .ended:
                hiding?.cancel()  // or it would hide the pointer over another window
                hide()
            }
        }
        .contextMenu {
            if let player = app.player {
                PlaybackMenuItems(player: player)
                Divider()
            }
            Button(
                isFullScreen ? "Exit Full Screen" : "Enter Full Screen",
                systemImage: isFullScreen
                    ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
            ) {
                // Its own window, found by its scene's ID: a right click doesn't make it the key window.
                NSApp.windows.first { $0.identifier?.rawValue == MacWindow.visualizer }?.toggleFullScreen(nil)
            }
            Divider()
            Picker("Show", selection: $page) {
                Label("Oscilloscope", systemImage: "waveform.path").tag(NowPlayingArtwork.Page.oscilloscope)
                Label("Spectrum", systemImage: "chart.bar.fill").tag(NowPlayingArtwork.Page.spectrum)
            }
            .pickerStyle(.inline)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) {
            if ($0.object as? NSWindow)?.identifier?.rawValue == MacWindow.visualizer { isFullScreen = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) {
            if ($0.object as? NSWindow)?.identifier?.rawValue == MacWindow.visualizer { isFullScreen = false }
        }
        .onAppear { app.openWindow = openWindow }  // for the menu bar icon's menu, when no library window opened
        .onDisappear { hiding?.cancel() }
        .tint(accent.color)
    }

    private func controls(_ player: PlaybackController) -> some View {
        HStack(spacing: 16) {
            Button("Previous", systemImage: "backward.fill") { player.previous() }
            PlayPauseButton(player: player).font(.title2)
            Button("Next", systemImage: "forward.fill") { player.next() }
            Divider().frame(height: 20)
            Button("Up Next", systemImage: "list.bullet") { showsUpNext.toggle() }
                .popover(isPresented: $showsUpNext) { UpNextView(player: player).frame(width: 360, height: 480) }
            Button("Show Main Window", systemImage: "macwindow") { MacWindow.showMain(openWindow) }
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .font(.title3)
        .tint(.white)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .glassEffect()
        .onHover { overControls = $0 }
        .onChange(of: showsUpNext) { if !showsUpNext { reveal() } }
        .allowsHitTesting(showsControls)
        .accessibilityHidden(!showsControls)
    }

    private func reveal() {
        withAnimation(.easeOut(duration: 0.2)) { showsControls = true }
        hiding?.cancel()
        hiding = Task {
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { hide(pointer: true) }
        }
    }

    /// Unless the pointer is on them or Up Next is open. Resting in the window, the pointer hides too, until it moves.
    private func hide(pointer: Bool = false) {
        guard !overControls, !showsUpNext else { return }
        withAnimation(.easeIn(duration: 0.4)) { showsControls = false }
        if pointer { NSCursor.setHiddenUntilMouseMoves(true) }
    }
}
