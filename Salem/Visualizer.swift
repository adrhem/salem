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

/// The spectrum, as bars of rounded segments from the bass to the treble that rise at once and fall slowly, lit as the
/// meters of old hi-fi: green, then yellow, red at the top. Not the accent: here the color says how loud. Low while
/// there are no samples at the player's position.
struct SpectrumAnalyzer: View {
    let engine: AVQueuePlayerEngine
    let isPlaying: Bool
    /// The levels drawn, in dB: a band at the bottom shows a stub, one at the top the full height.
    var range: ClosedRange<Float> = -60 ... -10
    /// How many segments make a bar's full height: they light whole, as on a fluorescent or LED meter.
    var segments = 24
    /// The space between bars, and between segments, as a share of each one's slot.
    var gap: CGFloat = 0.25
    // ponytail: at 2,048 samples a bin is ~23 Hz wide, so the lowest bars share a bin and move together; a longer FFT
    // for the bass would split them.
    @State private var spectrum = Spectrum(bands: 32)
    /// Green in the lower third, yellow by the middle, red in the top fifth.
    private static let colors = Gradient(stops: [
        .init(color: .green, location: 0.3), .init(color: .yellow, location: 0.55), .init(color: .red, location: 0.8),
    ])

    var body: some View {
        Visualizer(engine: engine, isPlaying: isPlaying, label: "Spectrum") { context, size, tap, time in
            let rate = tap?.sampleRate ?? 0
            let samples =
                tap?.samples(endingAt: time, count: Spectrum.size) ?? [Float](repeating: 0, count: Spectrum.size)
            // The bars fall by the track's clock, which stands still while paused, as the drawing does.
            let levels = spectrum.levels(of: samples, sampleRate: rate > 0 ? rate : 48_000, at: time)
            let inset = size.width / 16
            let slot = (size.width - 2 * inset) / CGFloat(levels.count)
            let bottom = size.height - inset
            let pitch = (bottom - inset) / CGFloat(segments)
            let segment = CGSize(width: slot * (1 - gap), height: pitch * (1 - gap))
            // The lit segments only, in one path: a single fill, cheaper than masking the bars every frame.
            var bars = Path()
            for (index, level) in levels.enumerated() {
                let share = min(max((level - range.lowerBound) / (range.upperBound - range.lowerBound), 0), 1)
                let x = inset + (CGFloat(index) + gap / 2) * slot
                for lit in 0..<max(Int((share * Float(segments)).rounded()), 1) {  // at least a stub
                    let y = bottom - CGFloat(lit + 1) * pitch + pitch * gap / 2
                    bars.addRoundedRect(
                        in: CGRect(origin: CGPoint(x: x, y: y), size: segment),
                        cornerSize: CGSize(width: segment.height / 2, height: segment.height / 2))
                }
            }
            // One gradient over the whole height, so a bar turns yellow, then red, only as it gets that high.
            context.fill(
                bars,
                with: .linearGradient(
                    Self.colors, startPoint: CGPoint(x: 0, y: bottom), endPoint: CGPoint(x: 0, y: inset)))
        }
    }
}
