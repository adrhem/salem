import SalemCore
import SalemLibrary
import SalemPlayback
import SwiftUI

/// The current track, large: cover, title, position, and the few controls that matter.
struct NowPlayingView: View {
    @Environment(AppDelegate.self) private var app
    @State private var showsCover = false

    var body: some View {
        if let player = app.player, let id = player.queue?.current, let track = app.track(id) {
            VStack(spacing: 28) {
                Button {
                    showsCover = true
                } label: {
                    Cover(url: app.coverURL(of: track))
                        .clipShape(.rect(cornerRadius: 12))
                        .shadow(radius: 16, y: 8)
                }
                .buttonStyle(.plain)
                .disabled(track.artworkID == nil)
                .accessibilityLabel("Show Cover")
                .coverViewer(app.coverURL(of: track), isPresented: $showsCover)
                VStack(spacing: 4) {
                    Text(track.title ?? "Untitled").font(.title2.bold())
                    Text([track.artist, track.album].compactMap(\.self).joined(separator: " · "))
                        .foregroundStyle(.secondary)
                }
                .multilineTextAlignment(.center)
                .lineLimit(2)
                ProgressBar(player: player, duration: track.duration)
                HStack(spacing: 48) {
                    Button("Previous", systemImage: "backward.fill") { player.previous() }
                    Button(
                        player.isPlaying ? "Pause" : "Play", systemImage: player.isPlaying ? "pause.fill" : "play.fill"
                    ) {
                        player.togglePlayPause()
                    }
                    .font(.system(size: 44))
                    Button("Next", systemImage: "forward.fill") { player.next() }
                }
                .font(.title)
                .labelStyle(.iconOnly)
                .tint(.primary)
                HStack {
                    Button("Shuffle", systemImage: "shuffle") { player.setShuffle(!player.rules.shuffle) }
                        .foregroundStyle(player.rules.shuffle ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                        .accessibilityValue(player.rules.shuffle ? "On" : "Off")
                    Spacer()
                    if let format = track.format { FormatBadge(format: format) }
                    Spacer()
                    RepeatButton(player: player)
                }
                .font(.subheadline)
            }
            .padding(24)
        } else {
            ContentUnavailableView("Nothing playing", systemImage: "music.note")
        }
    }
}

/// The playing track's codec in the accent color ("FLAC"), with a box when it's stored remuxed into MP4 (plan D2).
/// A tap shows the details: sample rate, bit depth, channels, bitrate, how it's stored.
struct FormatBadge: View {
    let format: AudioFormat
    @AppStorage(Accent.key) private var accent = Accent.red
    @State private var showsDetails = false

    var body: some View {
        Button {
            showsDetails = true
        } label: {
            HStack(spacing: 4) {
                Text(format.codec)
                if format.remuxed {
                    Image(systemName: "shippingbox.fill").accessibilityLabel("Remuxed into MP4")
                }
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(accent.color)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(accent.color.opacity(0.15), in: .capsule)
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Shows the format's details")
        .popover(isPresented: $showsDetails) {
            FormatDetails(format: format).presentationCompactAdaptation(.popover)
        }
    }
}

/// The format of the playing track, one line per property.
struct FormatDetails: View {
    let format: AudioFormat

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
            row("Codec", "\(format.codec), \(format.isLossless ? "lossless" : "lossy")")
            row(
                "Sample rate",
                "\((Double(format.sampleRate) / 1000).formatted(.number.precision(.fractionLength(0...1)))) kHz")
            if let bitDepth = format.bitDepth { row("Bit depth", "\(bitDepth)-bit") }
            if let channels = format.channels {
                row("Channels", channels == 1 ? "Mono" : channels == 2 ? "Stereo" : "\(channels)")
            }
            if let bitrate = format.bitrate { row("Bitrate", "\((bitrate / 1000).formatted()) kbps") }
            row("Stored as", format.remuxed ? "Remuxed into MP4, sample-exact" : "The original file")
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

/// Off → all → one → off.
struct RepeatButton: View {
    let player: PlaybackController

    var body: some View {
        let mode = player.rules.repeatMode
        Button("Repeat", systemImage: mode == .one ? "repeat.1" : "repeat") {
            player.setRepeat(mode == .off ? .all : mode == .all ? .one : .off)
        }
        .foregroundStyle(mode == .off ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
        .accessibilityValue(mode == .off ? "Off" : mode == .all ? "All" : "One")
    }
}

/// Elapsed and remaining time, and a slider that seeks once you let go (zero-tolerance seeks are not free).
///
/// Letting go isn't always reported: in the Now Playing sheet, the end of a drag often never reaches
/// `onEditingChanged` (the sheet's own drag gesture takes the touch), and the slider stayed where it was left without
/// seeking. So a drag also seeks once it rests for a moment; a reported end seeks at once.
struct ProgressBar: View {
    let player: PlaybackController
    let duration: TimeInterval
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
