import AVKit
import SalemCore
import SalemLibrary
import SalemPlayback
import SwiftUI

/// The current track, large. One kind of element per level (AGENTS.md, Now Playing layout): the cover; title, artist
/// (a link to their albums) and album; the position with the format beside it; the playback controls; and a bottom
/// bar of ways out (Up Next, AirPlay, a menu of actions). The cover takes the room that's left, so the rest fits an iPhone SE.
struct NowPlayingView: View {
    @Environment(AppDelegate.self) private var app
    @AppStorage(Accent.key) private var accent = Accent.red
    @AppStorage(AppDelegate.replayGainKey) private var replayGain = true
    @State private var showsCover = false
    @State private var showsUpNext = false
    @Environment(\.dismiss) private var dismiss
    /// The playing track's album and its artist (plan D14); nil when it forms none, or none is tagged.
    @State private var album: AlbumID?
    @State private var artist: Artist?

    var body: some View {
        Group {
            if let player = app.player, let id = player.queue?.current, let track = app.track(id) {
                VStack(spacing: 20) {
                    Button {
                        showsCover = true
                    } label: {
                        Cover(url: app.coverURL(of: track))
                            .clipShape(.rect(cornerRadius: 12))
                            .shadow(radius: 16, y: 8)
                    }
                    .buttonStyle(.plain)
                    .disabled(track.artworkID == nil)
                    .coverActions(app.coverURL(of: track))
                    .accessibilityLabel("Show Cover")
                    .coverViewer(app.coverURL(of: track), isPresented: $showsCover)
                    .frame(maxHeight: .infinity)  // what's left: smaller on an SE, never pushing the controls out
                    #if DEBUG
                        if let engine = app.engine { TapReadout(engine: engine) }
                    #endif
                    VStack(spacing: 2) {
                        Text(track.title ?? "Untitled").font(.title3.bold())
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
                                    ? ReplayGain(tags: track.tags).summary(player.replayGainMode) : "Off")
                        }
                    }
                    HStack {
                        ShuffleButton(player: player)
                        Spacer()
                        Button("Previous", systemImage: "backward.fill") { player.previous() }.font(.title)
                        Spacer()
                        Button(
                            player.isPlaying ? "Pause" : "Play",
                            systemImage: player.isPlaying ? "pause.fill" : "play.fill"
                        ) {
                            player.togglePlayPause()
                        }
                        .font(.system(size: 44))
                        Spacer()
                        Button("Next", systemImage: "forward.fill") { player.next() }.font(.title)
                        Spacer()
                        RepeatButton(player: player)
                    }
                    .labelStyle(.iconOnly)
                    .tint(.primary)
                    HStack(spacing: 72) {
                        Button("Up Next", systemImage: "list.bullet") { showsUpNext = true }
                            .labelStyle(.iconOnly)
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 44)
                        AirPlayButton(activeTint: accent.color).frame(width: 44, height: 44)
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
                .padding(.horizontal, 24)
                .padding(.top, 32)
                .padding(.bottom, 8)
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
            } else {
                ContentUnavailableView("Nothing playing", systemImage: "music.note")
            }
        }
        .newPlaylistAlert()  // "New Playlist…" from the menu above: this sheet covers RootView's
    }

    /// Closes Now Playing and opens `destination` in the Library tab.
    private func go(to destination: some Hashable) {
        app.show(destination)
        dismiss()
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
struct AirPlayButton: UIViewRepresentable {
    let activeTint: Color

    func makeUIView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView()
        picker.prioritizesVideoDevices = false
        picker.tintColor = .secondaryLabel
        picker.accessibilityLabel = "AirPlay"
        return picker
    }

    func updateUIView(_ picker: AVRoutePickerView, context: Context) {
        picker.activeTintColor = UIColor(activeTint)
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
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { if !rows.isEmpty { EditButton() } }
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
        TrackRow(title: track.title ?? "Untitled", artist: track.artist, duration: track.duration, isCurrent: isCurrent)
    }

    /// "Shuffled · Repeat All", "Least Played First · Repeat All"
    private var header: String {
        let rules = player.rules
        let order = !rules.shuffle ? "In Order" : rules.leastPlayedFirst ? "Least Played First" : "Shuffled"
        return switch rules.repeatMode {
        case .off: order
        case .all: "\(order) · Repeat All"
        case .one: "\(order) · Repeat One"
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
        guard let gain = gain(mode) else { return "Not tagged" }
        let decibels = gain.decibels.formatted(.number.precision(.fractionLength(2)).sign(strategy: .always()))
        return "\(gain.mode == .album ? "Album" : "Track") \(decibels) dB\(gain.decibels > 0 ? ", not raised" : "")"
    }
}

/// The format of the playing track, one line per property, its ReplayGain, and where its file came from.
struct FormatDetails: View {
    let format: AudioFormat
    let replayGain: String
    var location: (source: String, path: String)?

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
            row("Codec", "\(format.codec), \(format.isLossless ? "lossless" : "lossy")")
            if format.sampleRate > 0 {
                row(
                    "Sample rate",
                    "\((Double(format.sampleRate) / 1000).formatted(.number.precision(.fractionLength(0...1)))) kHz")
            }
            if let bitDepth = format.bitDepth { row("Bit depth", "\(bitDepth)-bit") }
            if let channels = format.channels {
                row("Channels", channels == 1 ? "Mono" : channels == 2 ? "Stereo" : "\(channels)")
            }
            if let bitrate = format.bitrate { row("Bitrate", "\((bitrate / 1000).formatted()) kbps") }
            row("Stored as", format.remuxed ? "Remuxed into MP4, sample-exact" : "The original file")
            row("ReplayGain", replayGain)
            if let location {
                row("Source", location.source)
                row("Path", location.path)
            }
        }
        .font(.footnote)
        .padding()
    }

    private func row(_ name: String, _ value: String) -> some View {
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
    /// Between the elapsed and the remaining time: the format.
    @ViewBuilder var center: () -> Center
    /// Where the slider was dragged to, until the seek.
    @State private var scrubbing: TimeInterval?
    @State private var pendingSeek: Task<Void, Never>?

    var body: some View {
        // Redraws twice a second while playing, never while paused.
        TimelineView(.animation(minimumInterval: 0.5, paused: !player.isPlaying)) { _ in
            let time = min(scrubbing ?? player.elapsed, duration)
            VStack {
                Slider(value: Binding(get: { time }, set: drag), in: 0...max(duration, 1)) { editing in
                    if !editing { seek() }
                }
                .accessibilityLabel("Position")
                HStack {
                    Text(format(time))
                    Spacer()
                    center()
                    Spacer()
                    Text("-" + format(duration - time))
                }
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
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
                Text(track?.title ?? "Untitled").font(.body.weight(.semibold))
                if let artist = track?.artist {
                    Text(artist).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            .lineLimit(1)
            Spacer()
            Button(player.isPlaying ? "Pause" : "Play", systemImage: player.isPlaying ? "pause.fill" : "play.fill") {
                player.togglePlayPause()
            }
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
#if DEBUG
    /// Spike (Phase 9, D24): what the tap holds at the player's position. How far ahead it decodes shows each output's
    /// latency; the meter, from the samples at the position, shows by eye whether drawing would match what's heard.
    /// Thrown away once the results are in D24.
    struct TapReadout: View {
        let engine: AVQueuePlayerEngine

        var body: some View {
            TimelineView(.animation) { _ in
                let time = engine.elapsed
                let status = engine.tap?.status(at: time)
                let level = level(at: time)
                VStack(alignment: .leading, spacing: 4) {
                    Text(
                        status.map {
                            String(format: "ahead %.3f s · %d Hz · tap %.3f%%", $0.ahead, $0.sampleRate, $0.load * 100)
                        } ?? "tap: no samples")
                    Text(level.map { String(format: "level %.1f dB", $0) } ?? "level: nothing at this time")
                    GeometryReader { geometry in
                        Capsule().fill(.tint)
                            .frame(width: geometry.size.width * CGFloat(min(max(((level ?? -60) + 60) / 60, 0), 1)))
                    }
                    .frame(height: 8)
                }
                .font(.caption.monospacedDigit())
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(.ultraThinMaterial, in: .rect(cornerRadius: 8))
            }
            .task { await log() }
        }

        /// The RMS of the 2,048 samples ending at `time`, in dB.
        private func level(at time: TimeInterval) -> Float? {
            engine.tap?.samples(endingAt: time, count: 2_048).map { samples in
                20 * log10(max(sqrt(samples.reduce(0) { $0 + $1 * $1 } / Float(samples.count)), 1e-6))
            }
        }

        /// One line a second on stderr, read on the Mac through `devicectl device process launch --console`: "ahead"
        /// is a sawtooth (the tap decodes in blocks), so its range over 20 readings, next to the latency iOS reports for
        /// the route.
        private func log() async {
            var range: (low: Double, high: Double)?
            for reading in 1... {
                try? await Task.sleep(for: .milliseconds(50))
                if Task.isCancelled { return }
                let time = engine.elapsed
                guard let status = engine.tap?.status(at: time) else { continue }
                range = (min(range?.low ?? .infinity, status.ahead), max(range?.high ?? -.infinity, status.ahead))
                guard reading.isMultiple(of: 20), let (low, high) = range else { continue }
                range = nil
                let session = AVAudioSession.sharedInstance()
                let route = session.currentRoute.outputs.map(\.portType.rawValue).joined(separator: "+")
                let level = level(at: time)
                let line = String(
                    format:
                        "TAP t %.2f · ahead %.3f–%.3f s · route %@ latency %.3f s io %.3f s · %d Hz · tap %.3f%% · %@\n",
                    time, low, high, route, session.outputLatency, session.ioBufferDuration, status.sampleRate,
                    status.load * 100, level.map { String(format: "%.1f dB", $0) } ?? "no level")
                FileHandle.standardError.write(Data(line.utf8))
            }
        }
    }
#endif

struct Cover: View {
    let url: URL?
    var thumbnail: CGFloat?
    /// The SF Symbol shown while there's no cover.
    var placeholder = "music.note"
    @State private var image: UIImage?
    @Environment(\.displayScale) private var scale

    var body: some View {
        Color.secondary.opacity(0.15)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: placeholder).font(.largeTitle).foregroundStyle(.secondary)
                }
            }
            .clipped()
            .accessibilityHidden(true)
            .onDisappear { image = nil }
            .task(id: url) {
                guard let url, let file = UIImage(contentsOfFile: url.path) else {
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
                // The decode can't be cancelled: if the cell left the screen meanwhile, don't keep its image.
                guard !Task.isCancelled else { return }
                image = decoded
            }
    }
}
