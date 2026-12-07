import SalemPlayback
import SwiftUI

/// What every visualizer shares (plan D24): a black square in the cover's place, redrawn every frame on the GPU with the
/// playing item's samples at the player's position. Frozen while paused. The tap copies samples only while one is on
/// screen. A new visualizer is a `draw` function.
struct Visualizer: View {
    let engine: AVQueuePlayerEngine
    let isPlaying: Bool
    /// What VoiceOver reads, e.g. "Oscilloscope".
    let label: LocalizedStringKey
    /// Draws one frame: the item's samples (nil before the first track) and the position, in seconds.
    let draw: (inout GraphicsContext, CGSize, AudioTap?, TimeInterval) -> Void

    var body: some View {
        TimelineView(.animation(paused: !isPlaying)) { _ in
            let tap = engine.tap
            let time = engine.elapsed
            Canvas { context, size in draw(&context, size, tap, time) }
        }
        .aspectRatio(1, contentMode: .fit)
        .background(.black, in: .rect(cornerRadius: 12))
        .onAppear { AudioTap.reading(true) }
        .onDisappear { AudioTap.reading(false) }
        .accessibilityElement()
        .accessibilityLabel(label)
    }
}

/// The waveform at the player's position, in the accent color with a glow, held still on a steady tone by the trace's
/// trigger; a flat line while there are no samples there (just after a seek, or as it appears).
struct Oscilloscope: View {
    let engine: AVQueuePlayerEngine
    let isPlaying: Bool
    /// Seconds of sound across the width: ~21 ms shows a few periods of a voice or a bass line.
    var duration: TimeInterval = 0.021
    /// How much the wave is magnified. It saturates softly toward the edges (`tanh`), so it never leaves the square.
    var gain: Float = 2
    var lineWidth: CGFloat = 2
    /// The glow's radius, in points.
    var glow: CGFloat = 6
    @AppStorage(Accent.key) private var accent = Accent.red

    var body: some View {
        Visualizer(engine: engine, isPlaying: isPlaying, label: "Oscilloscope") { context, size, tap, time in
            let trace = tap?.trace(endingAt: time, duration: duration) ?? []
            let middle = size.height / 2
            let height = middle - glow - lineWidth  // room for the glow at the top and the bottom
            var path = Path()
            path.move(to: CGPoint(x: 0, y: middle))
            if trace.count > 1 {
                let step = size.width / CGFloat(trace.count - 1)
                for (index, sample) in trace.enumerated() {
                    path.addLine(
                        to: CGPoint(x: CGFloat(index) * step, y: middle - height * CGFloat(tanh(gain * sample))))
                }
            } else {
                path.addLine(to: CGPoint(x: size.width, y: middle))
            }
            context.addFilter(.shadow(color: accent.color, radius: glow))
            context.stroke(path, with: .color(accent.color), lineWidth: lineWidth)
        }
    }
}
