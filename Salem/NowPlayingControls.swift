import SalemCore
import SalemLibrary
import SalemPlayback
import SwiftUI

/// Shuffle: the accent when on, secondary when off; it bounces when it changes.
struct ShuffleButton: View {
    let player: PlaybackController
    @AppStorage(.accentColor) private var accent = Accent.red

    var body: some View {
        let on = player.rules.shuffle
        Button("Shuffle", systemImage: "shuffle") { player.setShuffle(!on) }
            .font(.title3)
            .foregroundStyle(on ? AnyShapeStyle(accent.color) : AnyShapeStyle(.secondary))
            .symbolEffect(.bounce, value: on)
            .accessibilityValue(on ? "On" : "Off")
    }
}

/// Off → all → one → off: the accent when on, secondary when off; it bounces when it changes.
struct RepeatButton: View {
    let player: PlaybackController
    @AppStorage(.accentColor) private var accent = Accent.red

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

/// The playing track's format and quality in the accent color ("FLAC 24/96", "AAC 256"), between the times. A tap
/// shows the details: sample rate, bit depth, channels, bitrate, how it's stored (plan D2) and where it came from.
struct FormatBadge: View {
    let format: AudioFormat
    let track: TrackID
    let replayGain: String
    private var app: AppDelegate { .shared }
    @AppStorage(.accentColor) private var accent = Accent.red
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
        .task(id: track) { location = await app.read("Track location") { try await $0.location(of: track) } }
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
                let decoded = await decodedImage(url, maxPixels: thumbnail.map { $0 * scale })
                // The decode can't be cancelled: if the cell left the screen meanwhile, don't keep its image.
                guard !Task.isCancelled else { return }
                image = decoded
            }
    }
}
