import SalemCore
import SalemLibrary
import SalemPlayback
import SwiftUI

/// The current track, large: cover, title, position, and the few controls that matter.
struct NowPlayingView: View {
    @Environment(AppDelegate.self) private var app

    var body: some View {
        if let player = app.player, let id = player.queue?.current, let track = app.track(id) {
            VStack(spacing: 28) {
                Cover(url: app.coverURL(of: track))
                    .clipShape(.rect(cornerRadius: 12))
                    .shadow(radius: 16, y: 8)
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
                        .tint(player.rules.shuffle ? .accentColor : .secondary)
                        .accessibilityValue(player.rules.shuffle ? "On" : "Off")
                    Spacer()
                    RepeatButton(player: player)
                }
                .labelStyle(.iconOnly)
            }
            .padding(24)
        } else {
            ContentUnavailableView("Nothing playing", systemImage: "music.note")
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
        .tint(mode == .off ? .secondary : .accentColor)
        .accessibilityValue(mode == .off ? "Off" : mode == .all ? "All" : "One")
    }
}

/// Elapsed and remaining time, and a slider that seeks once you let go (zero-tolerance seeks are not free).
struct ProgressBar: View {
    let player: PlaybackController
    let duration: TimeInterval
    @State private var scrubbing: TimeInterval?

    var body: some View {
        // Redraws twice a second while playing, never while paused.
        TimelineView(.animation(minimumInterval: 0.5, paused: !player.isPlaying)) { _ in
            let time = min(scrubbing ?? player.elapsed, duration)
            VStack {
                Slider(value: Binding(get: { time }, set: { scrubbing = $0 }), in: 0...max(duration, 1)) { editing in
                    if !editing, let scrubbing {
                        player.seek(to: scrubbing)
                        self.scrubbing = nil
                    }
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

    private func format(_ seconds: TimeInterval) -> String {
        Duration.seconds(seconds.rounded(.down)).formatted(.time(pattern: .minuteSecond))
    }
}

/// The current track docked above the bottom edge; a tap opens Now Playing.
struct MiniPlayer: View {
    let player: PlaybackController
    let open: () -> Void
    @Environment(AppDelegate.self) private var app

    var body: some View {
        let track = player.queue?.current.flatMap(app.track)
        HStack(spacing: 12) {
            Cover(url: track.flatMap { app.coverURL(of: $0, thumbnail: true) }, thumbnail: 44)
                .frame(width: 44, height: 44)
                .clipShape(.rect(cornerRadius: 6))
            VStack(alignment: .leading) {
                Text(track?.title ?? "Untitled")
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
        .padding(10)
        .contentShape(.rect)
        .onTapGesture(perform: open)
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Opens Now Playing")
        .glassEffect(in: .rect(cornerRadius: 16))
        .padding(.horizontal)
    }
}

/// A cover from the artwork store, decoded off the main thread: downscaled to `thumbnail` points when given, else
/// prepared for display at its stored size (at most 1,500 px, plan D16).
struct Cover: View {
    let url: URL?
    var thumbnail: CGFloat?
    @State private var image: UIImage?
    @Environment(\.displayScale) private var scale

    var body: some View {
        Color.secondary.opacity(0.15)
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: "music.note").font(.largeTitle).foregroundStyle(.secondary)
                }
            }
            .clipped()
            .accessibilityHidden(true)
            .task(id: url) {
                guard let url, let file = UIImage(contentsOfFile: url.path) else {
                    image = nil
                    return
                }
                if let thumbnail {
                    image = await file.byPreparingThumbnail(
                        ofSize: CGSize(width: thumbnail * scale, height: thumbnail * scale))
                } else {
                    image = await file.byPreparingForDisplay()
                }
            }
    }
}
