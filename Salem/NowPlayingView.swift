import SalemCore
import SalemLibrary
import SalemPlayback
import SwiftUI

/// The current track, large. One kind of element per level (AGENTS.md, Now Playing layout): the cover; title, artist
/// (a link to their albums) and album; the position with the format beside it; the playback controls; and a bottom
/// bar of ways out (Up Next, AirPlay, lyrics, a menu of actions). The cover takes the room that's left, so the rest fits an iPhone SE.
/// Where there's width and it's wider than tall, two columns, with Up Next or the lyrics as a panel (plan D30).
struct NowPlayingView: View {
    private var app: AppDelegate { .shared }
    @Environment(Navigation.self) private var navigation
    @AppStorage(.accentColor) private var accent = Accent.red
    @AppStorage(.replayGain) private var replayGain = true
    @State private var showsUpNext = false
    @State private var showsLyrics = false
    /// Presented full screen (an iPad), not as a sheet: a close button, since it can't be swiped down.
    var coversScreen = false
    /// Switches between full screen and a sheet where there's room for both (an iPad); nil on the iPhone.
    var resize: (() -> Void)?
    /// What shows under the controls in two columns, remembered (D15).
    @AppStorage(.nowPlayingPanel) private var panel = Panel.upNext
    @State private var landscape = false
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.dismiss) private var dismiss
    /// The playing track's album and its artist (plan D14); nil when it forms none, or none is tagged.
    @State private var album: AlbumID?
    @State private var artist: Artist?

    var body: some View {
        Group {
            if let player = app.player, let id = player.queue?.current, let track = app.track(id) {
                Group {
                    if wide {
                        // Two columns: the cover or visualizer beside the controls, Up Next or the lyrics under them.
                        HStack(spacing: 48) {
                            NowPlayingArtwork(track: track, isPlaying: player.isPlaying)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                            VStack(spacing: 20) {
                                controls(track, id: id, player: player, wide: true)
                                switch panel {
                                case .upNext: UpNextView(player: player).clipShape(.rect(cornerRadius: 16))
                                case .lyrics: LyricsView(player: player).clipShape(.rect(cornerRadius: 16))
                                case .none: EmptyView()
                                }
                            }
                            .frame(maxWidth: 480)
                        }
                        .padding(.horizontal, 32)
                        .padding(.bottom, 24)
                    } else {
                        VStack(spacing: 20) {
                            // What's left: smaller on an SE, never pushing the controls out.
                            NowPlayingArtwork(track: track, isPlaying: player.isPlaying).frame(maxHeight: .infinity)
                            controls(track, id: id, player: player, wide: false)
                        }
                        .padding(.horizontal, 24)
                        .padding(.bottom, 8)
                    }
                }
                .padding(.top, coversScreen || resize != nil ? 64 : 32)  // under the buttons in the corners
                .task(id: track.albumKey) {
                    var found: (AlbumID?, Artist?) = (nil, nil)
                    if let key = track.albumKey {
                        found = (
                            await app.read("Now Playing album") { try await $0.album(key) }?.id,
                            await app.read("Now Playing artist") { try await $0.artist(of: key) }
                        )
                    }
                    guard !Task.isCancelled else { return }
                    (album, artist) = found
                }
                .sheet(isPresented: $showsUpNext) {
                    UpNextView(player: player)
                        .presentationDetents([.medium, .large])
                        .presentationDragIndicator(.visible)
                }
                .sheet(isPresented: $showsLyrics) {
                    LyricsView(player: player)
                        .presentationDetents([.medium, .large])
                        .presentationDragIndicator(.visible)
                }
            } else {
                ContentUnavailableView("Nothing Playing", systemImage: "music.note")
            }
        }
        .overlay(alignment: .topLeading) {
            if coversScreen {
                Button("Close", systemImage: "chevron.down") { dismiss() }
                    .keyboardShortcut(.cancelAction)  // Escape
                    .labelStyle(.iconOnly)
                    .font(.title3)
                    .buttonStyle(.glass)
                    .buttonBorderShape(.circle)
                    .padding()
            }
        }
        .overlay(alignment: .topTrailing) {
            if let resize {
                Button(
                    coversScreen ? "Exit Full Screen" : "Full Screen",
                    systemImage: coversScreen
                        ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                    action: resize
                )
                .labelStyle(.iconOnly)
                .font(.title3)
                .buttonStyle(.glass)
                .buttonBorderShape(.circle)
                .padding()
            }
        }
        .onGeometryChange(for: Bool.self) {
            $0.size.width > $0.size.height
        } action: {
            landscape = $0
        }
        .onChange(of: wide) { _, wide in
            // An Up Next or lyrics sheet open as it widens moves into the panel, instead of covering it.
            guard wide else { return }
            if showsUpNext { (panel, showsUpNext) = (.upNext, false) }
            if showsLyrics { (panel, showsLyrics) = (.lyrics, false) }
        }
        .newPlaylistAlert()  // "New Playlist…" from the menu below: this sheet covers RootView's
        .noticeBanner()
    }

    /// Title, artist (a link to their albums) and album; the position with the format beside it; the playback
    /// controls; and the bottom bar of ways out. `wide`: Up Next and Lyrics pick the panel beside the cover instead of
    /// opening sheets.
    @ViewBuilder
    private func controls(_ track: Track, id: TrackID, player: PlaybackController, wide: Bool) -> some View {
        VStack(spacing: 2) {
            Text(track.title ?? String(localized: "Untitled")).font(.title3.bold())
            if let name = track.artist {
                if let artist {
                    Button(name) { go(to: artist) }.accessibilityHint("Shows their albums")
                } else {
                    Text(name).foregroundStyle(.secondary)
                }
            }
            if let album = track.album { Text(album).foregroundStyle(.secondary) }
        }
        .lineLimit(1)
        ProgressBar(player: player, duration: track.duration) {
            if let format = track.format {
                FormatBadge(
                    format: format, track: id,
                    replayGain: replayGain
                        ? ReplayGain(tags: track.tags).summary(player.replayGainMode)
                        : String(localized: "Off"))
            }
        }
        HStack {
            ShuffleButton(player: player)
            Spacer()
            Button("Previous", systemImage: "backward.fill") { player.previous() }.font(.title)
            Spacer()
            PlayPauseButton(player: player)
                .font(.system(size: 44))
                .controlSize(.large)
            Spacer()
            Button("Next", systemImage: "forward.fill") { player.next() }.font(.title)
            Spacer()
            RepeatButton(player: player)
        }
        .labelStyle(.iconOnly)
        .tint(.primary)
        HStack {
            let showsUpNext = wide && panel == .upNext
            Button("Up Next", systemImage: "list.bullet") {
                if wide { toggle(.upNext) } else { self.showsUpNext = true }
            }
            .labelStyle(.iconOnly)
            .foregroundStyle(showsUpNext ? AnyShapeStyle(accent.color) : AnyShapeStyle(.secondary))
            .accessibilityValue(wide ? (showsUpNext ? "On" : "Off") : "")  // a toggle of the panel where it's wide
            .frame(width: 44, height: 44)
            Spacer()
            AirPlayButton(activeTint: accent.color).frame(width: 44, height: 44)
            Spacer()
            let hasLyrics = Lyrics(tags: track.tags) != nil
            let showsLyrics = wide && panel == .lyrics
            Button("Lyrics", systemImage: "quote.bubble") {
                if wide { toggle(.lyrics) } else { self.showsLyrics = true }
            }
            .labelStyle(.iconOnly)
            .foregroundStyle(
                showsLyrics
                    ? AnyShapeStyle(accent.color) : hasLyrics ? AnyShapeStyle(.secondary) : AnyShapeStyle(.quaternary)
            )
            .accessibilityValue(wide ? (showsLyrics ? "On" : "Off") : "")
            .frame(width: 44, height: 44)
            .disabled(!hasLyrics && !showsLyrics)  // its panel stays closable on a track without lyrics
            Spacer()
            Menu {
                AddToPlaylistMenu(addition: .tracks([id]))
                // Not while that album is what plays: it's where you came from.
                if let album, player.playlist?.source != .album(id: album) {
                    Button("Go to Album", systemImage: "square.stack") {
                        go(to: PlaylistSource.album(id: album))
                    }
                }
                if let artist {
                    Button("Go to Artist", systemImage: "music.microphone") { go(to: artist) }
                }
            } label: {
                Image(systemName: "ellipsis").frame(width: 44, height: 44)
            }
            .foregroundStyle(.secondary)
            .accessibilityLabel("More")
        }
        .font(.title3)
    }

    /// Two columns: where there's width and it's wider than tall.
    private var wide: Bool { sizeClass == .regular && landscape }

    /// Shows `shown` in the panel, or hides it if it's showing.
    private func toggle(_ shown: Panel) {
        panel = panel == shown ? .none : shown
    }

    /// Closes Now Playing and opens `destination` in the Library tab.
    private func go(to destination: some Hashable) {
        navigation.show(destination)
        dismiss()
    }

    enum Panel: String {
        case none, upNext, lyrics
    }
}

/// The cover, or the visualizer in its place (plan D24): on iOS pages swiped sideways, with dots; on the Mac, which
/// has no paged style, the one picked under it. Both are picked in the context menu too. Reduce Motion keeps the
/// cover alone, and so does AirPlay, where there are no samples to draw.
struct NowPlayingArtwork: View {
    let track: Track
    let isPlaying: Bool
    /// The Mac's picker under it; the mini player has no room for one (its context menu picks).
    var picksPage = true
    private var app: AppDelegate { .shared }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(macOS)
        @Environment(\.openWindow) private var openWindow
    #endif
    /// Remembered (D15).
    @AppStorage(.nowPlayingPage) private var page = Page.cover
    @State private var showsCover = false

    enum Page: String {
        case cover, oscilloscope, spectrum
    }

    var body: some View {
        let showsPages = !reduceMotion && app.engine.map { !$0.isOnAirPlay } ?? false
        let cover = Button {
            showsCover = true
        } label: {
            Cover(url: app.coverURL(of: track))
                .clipShape(.rect(cornerRadius: 12))
                .shadow(radius: 16, y: 8)
        }
        .buttonStyle(.plain)
        .disabled(track.artworkID == nil)
        .coverActions(app.coverURL(of: track)) { if showsPages { pagePicker.pickerStyle(.inline) } }
        .accessibilityLabel("Show Cover")
        .coverViewer(app.coverURL(of: track), isPresented: $showsCover)
        if showsPages, let engine = app.engine {
            #if os(iOS)
                TabView(selection: $page) {
                    cover.tag(Page.cover)
                    Oscilloscope(engine: engine, isPlaying: isPlaying)
                        .contextMenu { pagePicker.pickerStyle(.inline) }
                        .tag(Page.oscilloscope)
                    SpectrumAnalyzer(engine: engine, isPlaying: isPlaying)
                        .contextMenu { pagePicker.pickerStyle(.inline) }
                        .tag(Page.spectrum)
                }
                .tabViewStyle(.page)
                .indexViewStyle(.page(backgroundDisplayMode: .always))
            #else
                VStack {
                    switch page {
                    case .cover: cover
                    case .oscilloscope: visualizer(Oscilloscope(engine: engine, isPlaying: isPlaying))
                    case .spectrum: visualizer(SpectrumAnalyzer(engine: engine, isPlaying: isPlaying))
                    }
                    if picksPage { pagePicker.pickerStyle(.segmented).labelStyle(.iconOnly).labelsHidden() }
                }
            #endif
        } else {
            cover
        }
    }

    #if os(macOS)
        /// A double click, or its context menu, opens it in a window of its own (`VisualizerWindow`).
        private func visualizer(_ view: some View) -> some View {
            view
                .onTapGesture(count: 2) { openWindow(id: MacWindow.visualizer) }
                .contextMenu {
                    pagePicker.pickerStyle(.inline)
                    Button("Open in Window", systemImage: "macwindow") { openWindow(id: MacWindow.visualizer) }
                }
        }
    #endif

    private var pagePicker: some View {
        Picker("Show", selection: $page) {
            Label("Cover", systemImage: "photo").tag(Page.cover)
            Label("Oscilloscope", systemImage: "waveform.path").tag(Page.oscilloscope)
            Label("Spectrum", systemImage: "chart.bar.fill").tag(Page.spectrum)
        }
    }
}

/// The current track in the tab bar's accessory (the system draws its glass and sets its height: the cover and text
/// are as large as fits); a tap opens Now Playing.
struct MiniPlayer: View {
    let player: PlaybackController
    let open: () -> Void
    private var app: AppDelegate { .shared }

    var body: some View {
        let track = player.queue?.current.flatMap(app.track)
        HStack(spacing: 12) {
            Cover(url: track.flatMap { app.coverURL(of: $0, thumbnail: true) }, thumbnail: 38)
                .frame(width: 38, height: 38)
                .clipShape(.rect(cornerRadius: 8))
            VStack(alignment: .leading, spacing: 1) {
                Text(track?.title ?? String(localized: "Untitled")).font(.body.weight(.semibold))
                if let artist = track?.artist {
                    Text(artist).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            Spacer()
            PlayPauseButton(player: player)
                .font(.title2)
                .labelStyle(.iconOnly)
                .tint(.primary)
        }
        .padding(.horizontal, 14)
        .contentShape(.rect)
        .onTapGesture(perform: open)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Opens Now Playing")
    }
}
