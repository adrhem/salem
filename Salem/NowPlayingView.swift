import AVKit
import SalemCore
import SalemLibrary
import SalemPlayback
import SwiftUI

#if os(macOS)
    import AppKit
#endif

/// The current track, large. One kind of element per level (AGENTS.md, Now Playing layout): the cover; title, artist
/// (a link to their albums) and album; the position with the format beside it; the playback controls; and a bottom
/// bar of ways out (Up Next, AirPlay, lyrics, a menu of actions). The cover takes the room that's left, so the rest fits an iPhone SE.
/// Where there's width and it's wider than tall, two columns, with Up Next or the lyrics as a panel (plan D30).
struct NowPlayingView: View {
    @Environment(AppDelegate.self) private var app
    @Environment(Navigation.self) private var navigation
    @AppStorage(Accent.key) private var accent = Accent.red
    @AppStorage(AppDelegate.replayGainKey) private var replayGain = true
    @State private var showsUpNext = false
    @State private var showsLyrics = false
    /// Presented full screen (an iPad), not as a sheet: a close button, since it can't be swiped down.
    var coversScreen = false
    /// Switches between full screen and a sheet where there's room for both (an iPad); nil on the iPhone.
    var resize: (() -> Void)?
    /// What shows under the controls in two columns, remembered (D15).
    @AppStorage("nowPlaying.panel") private var panel = Panel.upNext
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
                    if let key = track.albumKey, let database = app.scanner?.database {
                        found = ((try? await database.album(key))?.id, try? await database.artist(of: key))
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
                ContentUnavailableView("Nothing playing", systemImage: "music.note")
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
    @Environment(AppDelegate.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    #if os(macOS)
        @Environment(\.openWindow) private var openWindow
    #endif
    /// Remembered (D15).
    @AppStorage("nowPlaying.page") private var page = Page.cover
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

/// Shuffle: the accent when on, secondary when off; it bounces when it changes.
struct ShuffleButton: View {
    let player: PlaybackController
    @AppStorage(Accent.key) private var accent = Accent.red

    var body: some View {
        let on = player.rules.shuffle
        Button("Shuffle", systemImage: "shuffle") { player.setShuffle(!on) }
            .font(.title3)
            .foregroundStyle(on ? AnyShapeStyle(accent.color) : AnyShapeStyle(.secondary))
            .symbolEffect(.bounce, value: on)
            .accessibilityValue(on ? "On" : "Off")
    }
}

/// An AirPlay button: the system's route picker, in the accent while playing somewhere else.
#if os(iOS)
    struct AirPlayButton: UIViewRepresentable {
        let activeTint: Color

        func makeUIView(context: Context) -> AVRoutePickerView {
            let picker = AVRoutePickerView()
            picker.prioritizesVideoDevices = false
            picker.tintColor = .secondaryLabel
            picker.accessibilityLabel = String(localized: "AirPlay")
            return picker
        }

        func updateUIView(_ picker: AVRoutePickerView, context: Context) {
            picker.activeTintColor = UIColor(activeTint)
        }
    }
#else
    struct AirPlayButton: NSViewRepresentable {
        let activeTint: Color

        func makeNSView(context: Context) -> AVRoutePickerView {
            let picker = AVRoutePickerView()
            picker.isRoutePickerButtonBordered = false
            picker.setRoutePickerButtonColor(.secondaryLabelColor, for: .normal)
            picker.setAccessibilityLabel(String(localized: "AirPlay"))
            return picker
        }

        func updateNSView(_ picker: AVRoutePickerView, context: Context) {
            picker.setRoutePickerButtonColor(NSColor(activeTint), for: .active)
        }
    }
#endif

/// The playing track's lyrics (plan D27), following the track while open. Synced lyrics follow its time; a tap on a
/// line plays from it.
struct LyricsView: View {
    let player: PlaybackController
    @Environment(AppDelegate.self) private var app
    /// The line tapped while paused: the timeline doesn't redraw then, so it's shown from here until playback goes on.
    @State private var tapped: TimeInterval?

    var body: some View {
        let track = player.queue?.current.flatMap(app.track)
        NavigationStack {
            Group {
                switch track.flatMap({ Lyrics(tags: $0.tags) }) {
                case .synced(let lines):
                    // A few times a second while playing, never while paused.
                    TimelineView(.animation(minimumInterval: 0.25, paused: !player.isPlaying)) { _ in
                        SyncedLyrics(
                            lines: lines,
                            current: Lyrics.synced(lines).line(
                                at: player.isPlaying ? player.elapsed : tapped ?? player.elapsed)
                        ) { time in
                            player.seek(to: time)
                            tapped = time
                        }
                    }
                case .plain(let text):
                    ScrollView {
                        Text(text)
                            .font(.title3)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                    }
                case nil:
                    ContentUnavailableView("No Lyrics", systemImage: "quote.bubble")
                }
            }
            .navigationTitle(track?.title ?? String(localized: "Lyrics"))
            .inlineNavigationTitle()
        }
        .onChange(of: player.isPlaying) { tapped = nil }
        .onChange(of: player.queue?.current) { tapped = nil }
    }
}

private struct SyncedLyrics: View {
    let lines: [Lyrics.Line]
    let current: Int?
    let seek: (TimeInterval) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    ForEach(lines.indices, id: \.self) { index in
                        Button {
                            seek(lines[index].time)
                        } label: {
                            Text(lines[index].text.isEmpty ? "♪" : lines[index].text)
                                .font(.title2.bold())
                                .foregroundStyle(index == current ? .primary : .tertiary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(index == current ? .isSelected : [])
                        .accessibilityHint("Plays from this line")
                        .id(index)
                    }
                }
                .padding()
            }
            .onChange(of: current, initial: true) { _, current in
                withAnimation(reduceMotion ? nil : .default) { proxy.scrollTo(current ?? 0, anchor: .center) }
            }
        }
    }
}

/// What played before the current track in this cycle (History, above) and what plays after it (plan D21), in order.
/// It opens on the current track. A tap plays a track now; Play Next brings a played one back; Edit reorders and
/// removes. Changes last until the playlist starts over.
struct UpNextView: View {
    let player: PlaybackController
    @Environment(AppDelegate.self) private var app
    @State private var tracks: [TrackID: Track] = [:]
    @State private var scrolledToCurrent = false
    @AppStorage(Accent.key) private var accent = Accent.red

    // ponytail: shows the 200 tracks on each side of the current one only; all of a 20,000-track queue would be
    // fetched and diffed on every change. Loading more on scroll would show the rest.
    private static let shown = 200

    var body: some View {
        let upNext = player.queue?.upNext ?? []
        let rows = Array(upNext.prefix(Self.shown))
        // The last ones only, not `played` whole: late in a 20,000-track cycle that's thousands of IDs per update.
        let history =
            player.queue.map { queue in queue.order[..<queue.position].suffix(Self.shown).map { queue.trackIDs[$0] } }
            ?? []
        NavigationStack {
            ScrollViewReader { proxy in
                List {
                    if !history.isEmpty {
                        Section("History") {
                            ForEach(history, id: \.self) { id in
                                Button {
                                    player.jump(to: id)
                                } label: {
                                    if let track = tracks[id] { row(track, isCurrent: false) } else { Text(" ") }
                                }
                                .tint(.primary)
                                .swipeActions(edge: .leading) {
                                    Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
                                        player.playNext(id)
                                    }
                                    .tint(accent.color)
                                }
                                .contextMenu {
                                    Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
                                        player.playNext(id)
                                    }
                                }
                            }
                        }
                    }
                    if let current = player.queue?.current, let track = app.track(current) {
                        Section("Now Playing") { row(track, isCurrent: true).id(Self.currentID) }
                    }
                    upNextSection(rows: rows, total: upNext.count)
                }
                .navigationTitle("Up Next")
                .inlineNavigationTitle()
                .toolbar {
                    // A Mac list reorders by dragging and removes from the context menu.
                    #if os(iOS)
                        if !rows.isEmpty { EditButton() }
                    #endif
                }
                .task(id: history + rows) {
                    tracks = (try? await app.scanner?.database.tracks(history + rows)) ?? [:]
                    // Once the rows above have their real height, so the current track stays at the top.
                    if !scrolledToCurrent {
                        scrolledToCurrent = true
                        proxy.scrollTo(Self.currentID, anchor: .top)
                    }
                }
            }
        }
    }

    private static let currentID = "current"

    private func upNextSection(rows: [TrackID], total: Int) -> some View {
        Section {
            ForEach(rows, id: \.self) { id in
                Button {
                    player.jump(to: id)
                } label: {
                    if let track = tracks[id] { row(track, isCurrent: false) } else { Text(" ") }
                }
                .tint(.primary)
                .contextMenu {
                    if id != rows.first {
                        Button("Play Next", systemImage: "text.line.first.and.arrowtriangle.forward") {
                            player.playNext(id)
                        }
                    }
                    #if os(macOS)
                        // A Mac list has no swipe to delete.
                        Button("Remove", systemImage: "minus.circle", role: .destructive) {
                            if let index = rows.firstIndex(of: id) { player.removeUpNext([index]) }
                        }
                    #endif
                }
            }
            .onMove { player.moveUpNext($0, to: $1) }
            .onDelete { player.removeUpNext($0) }
        } header: {
            Text(header)
        } footer: {
            // Not visible from the list itself: edits are undone when the playlist starts over.
            VStack(alignment: .leading) {
                if total > rows.count { Text("And \(total - rows.count) more.") }
                Text("Changes last until the playlist starts over.")
            }
        }
    }

    private func row(_ track: Track, isCurrent: Bool) -> some View {
        TrackRow(
            title: track.title ?? String(localized: "Untitled"), artist: track.artist, duration: track.duration,
            isCurrent: isCurrent,
            available: app.canPlay(track.blobID))
    }

    /// "Shuffled · Repeat All", "Least Played First · Repeat All"
    private var header: String {
        let rules = player.rules
        let order =
            !rules.shuffle
            ? String(localized: "In Order")
            : rules.leastPlayedFirst ? String(localized: "Least Played First") : String(localized: "Shuffled")
        return switch rules.repeatMode {
        case .off: order
        case .all: String(localized: "\(order) · Repeat All")
        case .one: String(localized: "\(order) · Repeat One")
        }
    }
}

/// The playing track's format and quality in the accent color ("FLAC 24/96", "AAC 256"), between the times. A tap
/// shows the details: sample rate, bit depth, channels, bitrate, how it's stored (plan D2) and where it came from.
struct FormatBadge: View {
    let format: AudioFormat
    let track: TrackID
    let replayGain: String
    @Environment(AppDelegate.self) private var app
    @AppStorage(Accent.key) private var accent = Accent.red
    @State private var showsDetails = false
    @State private var location: (source: String, path: String)?

    var body: some View {
        Button {
            showsDetails = true
        } label: {
            Text(format.quality)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(accent.color)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(accent.color.opacity(0.15), in: .capsule)
                .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Shows the format's details")
        .popover(isPresented: $showsDetails) {
            FormatDetails(format: format, replayGain: replayGain, location: location)
                .presentationCompactAdaptation(.popover)
        }
        .task(id: track) { location = try? await app.scanner?.database.location(of: track) }
    }
}

extension AudioFormat {
    /// "FLAC 24/96", "ALAC 16/44.1" (bit depth / kHz), or "AAC 256" (kbps); the codec alone when that's unknown.
    var quality: String {
        if isLossless, let bitDepth, sampleRate > 0 {
            let kHz = (Double(sampleRate) / 1000).formatted(.number.precision(.fractionLength(0...1)))
            return "\(codec) \(bitDepth)/\(kHz)"
        }
        if !isLossless, let bitrate { return "\(codec) \(bitrate / 1000)" }
        return codec
    }
}

extension ReplayGain {
    /// What plays now: "Album −7.71 dB"; a positive gain isn't applied (plan D12, attenuation only).
    func summary(_ mode: Mode) -> String {
        guard let gain = gain(mode) else { return String(localized: "Not tagged") }
        let decibels = gain.decibels.formatted(.number.precision(.fractionLength(2)).sign(strategy: .always()))
        let shown =
            gain.mode == .album ? String(localized: "Album \(decibels) dB") : String(localized: "Track \(decibels) dB")
        return gain.decibels > 0 ? String(localized: "\(shown), not raised") : shown
    }
}

/// The format of the playing track, one line per property, its ReplayGain, and where its file came from.
struct FormatDetails: View {
    let format: AudioFormat
    let replayGain: String
    var location: (source: String, path: String)?

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
            row(
                "Codec",
                format.isLossless
                    ? String(localized: "\(format.codec), lossless") : String(localized: "\(format.codec), lossy"))
            if format.sampleRate > 0 {
                row(
                    "Sample rate",
                    "\((Double(format.sampleRate) / 1000).formatted(.number.precision(.fractionLength(0...1)))) kHz")
            }
            if let bitDepth = format.bitDepth { row("Bit depth", String(localized: "\(bitDepth)-bit")) }
            if let channels = format.channels {
                row(
                    "Channels",
                    channels == 1
                        ? String(localized: "Mono") : channels == 2 ? String(localized: "Stereo") : "\(channels)")
            }
            if let bitrate = format.bitrate { row("Bitrate", "\((bitrate / 1000).formatted()) kbps") }
            row(
                "Stored as",
                format.remuxed
                    ? String(localized: "Remuxed into MP4, sample-exact") : String(localized: "The original file"))
            row("ReplayGain", replayGain)
            if let location {
                row("Source", location.source)
                row("Path", location.path)
            }
        }
        .font(.footnote)
        .padding()
    }

    private func row(_ name: LocalizedStringKey, _ value: String) -> some View {
        GridRow {
            Text(name).foregroundStyle(.secondary)
            Text(value)
        }
    }
}

/// Off → all → one → off: the accent when on, secondary when off; it bounces when it changes.
struct RepeatButton: View {
    let player: PlaybackController
    @AppStorage(Accent.key) private var accent = Accent.red

    var body: some View {
        let mode = player.rules.repeatMode
        Button("Repeat", systemImage: mode == .one ? "repeat.1" : "repeat") {
            player.setRepeat(mode.cycled)
        }
        .font(.title3)
        .foregroundStyle(mode == .off ? AnyShapeStyle(.secondary) : AnyShapeStyle(accent.color))
        .symbolEffect(.bounce, value: mode)
        .accessibilityValue(mode == .off ? "Off" : mode == .all ? "All" : "One")
    }
}

/// Elapsed and remaining time, and a slider that seeks once you let go (zero-tolerance seeks are not free).
///
/// Letting go isn't always reported: in the Now Playing sheet, the end of a drag often never reaches
/// `onEditingChanged` (the sheet's own drag gesture takes the touch), and the slider stayed where it was left without
/// seeking. So a drag also seeks once it rests for a moment; a reported end seeks at once.
struct ProgressBar<Center: View>: View {
    let player: PlaybackController
    let duration: TimeInterval
    /// One line, the times beside the slider and no `center`: the Mac's toolbar.
    var compact = false
    /// Between the elapsed and the remaining time: the format.
    @ViewBuilder var center: () -> Center
    /// Where the slider was dragged to, until the seek.
    @State private var scrubbing: TimeInterval?
    @State private var pendingSeek: Task<Void, Never>?

    var body: some View {
        // Redraws twice a second while playing, never while paused.
        TimelineView(.animation(minimumInterval: 0.5, paused: !player.isPlaying)) { _ in
            let time = min(scrubbing ?? player.elapsed, duration)
            let slider = Slider(value: Binding(get: { time }, set: drag), in: 0...max(duration, 1)) { editing in
                if !editing { seek() }
            }
            .accessibilityLabel("Position")
            let remaining = Text(duration > 0 ? "-" + format(duration - time) : "–:––")  // unknown until downloaded
            if compact {
                HStack(spacing: 6) {
                    Text(format(time))
                    slider.controlSize(.mini)
                    remaining
                }
                .font(.caption2)
                .monospacedDigit()
                .foregroundStyle(.secondary)
            } else {
                VStack {
                    slider
                    HStack {
                        Text(format(time))
                        Spacer()
                        center()
                        Spacer()
                        remaining
                    }
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func drag(to time: TimeInterval) {
        scrubbing = time
        pendingSeek?.cancel()
        pendingSeek = Task {
            try? await Task.sleep(for: .milliseconds(300))
            if !Task.isCancelled { seek() }
        }
    }

    private func seek() {
        pendingSeek?.cancel()
        guard let scrubbing else { return }
        player.seek(to: scrubbing)
        self.scrubbing = nil
    }

    private func format(_ seconds: TimeInterval) -> String {
        Duration.seconds(seconds.rounded(.down)).formatted(.time(pattern: .minuteSecond))
    }
}

/// The current track in the tab bar's accessory (the system draws its glass and sets its height: the cover and text
/// are as large as fits); a tap opens Now Playing.
struct MiniPlayer: View {
    let player: PlaybackController
    let open: () -> Void
    @Environment(AppDelegate.self) private var app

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

/// A cover from the artwork store, decoded off the main thread: downscaled to `thumbnail` points when given, else
/// prepared for display at its stored size (at most 1,500 px, plan D16). Decoded when it appears and dropped when it
/// disappears, so a long grid holds only the covers near the screen.
struct Cover: View {
    let url: URL?
    var thumbnail: CGFloat?
    /// The SF Symbol shown while there's no cover.
    var placeholder = "music.note"
    @State private var image: PlatformImage?
    @Environment(\.displayScale) private var scale

    var body: some View {
        Color.secondary.opacity(0.15)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(platformImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: placeholder).font(.largeTitle).foregroundStyle(.secondary)
                }
            }
            .clipped()
            .accessibilityHidden(true)
            .onDisappear { image = nil }
            .task(id: url) {
                guard let url else {
                    image = nil
                    return
                }
                #if os(iOS)
                    guard let file = UIImage(contentsOfFile: url.path) else {
                        image = nil
                        return
                    }
                    let decoded =
                        if let thumbnail {
                            await file.byPreparingThumbnail(
                                ofSize: CGSize(width: thumbnail * scale, height: thumbnail * scale))
                        } else {
                            await file.byPreparingForDisplay()
                        }
                #else
                    let decoded = await decodedImage(url, maxPixels: thumbnail.map { $0 * scale })
                #endif
                // The decode can't be cancelled: if the cell left the screen meanwhile, don't keep its image.
                guard !Task.isCancelled else { return }
                image = decoded
            }
    }
}

/// Play or Pause. While the track downloads to play (plan D25), a spinning indicator in its place, which pauses.
struct PlayPauseButton: View {
    let player: PlaybackController

    var body: some View {
        let pauses = player.isPlaying || player.fetching != nil
        Button {
            player.togglePlayPause()
        } label: {
            Label {
                Text(pauses ? "Pause" : "Play")
            } icon: {
                if player.fetching != nil {
                    ProgressView()
                } else {
                    Image(systemName: pauses ? "pause.fill" : "play.fill")
                }
            }
        }
        .accessibilityValue(player.fetching != nil ? "Loading" : "")
    }
}
