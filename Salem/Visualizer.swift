import SalemPlayback
import SwiftUI

#if os(macOS)
    import AppKit
#endif

/// The visualizers' settings (D15), changed in Settings → Visualizer: their keys, and their defaults.
enum VisualizerStyle {
    /// The oscilloscope's glow, 0 (none) to 1.
    static let glowKey = "visualizer.oscilloscope.glow"
    static let glow = 0.5
    static let oscilloscopeScanlinesKey = "visualizer.oscilloscope.scanlines"
    static let oscilloscopeScanlines = false
    /// The oscilloscope's gain, 1 to 3.25.
    static let waveSizeKey = "visualizer.waveSize"
    static let waveSize = 1.5
    static let waveSizes = 1...3.25
    /// The oscilloscope's line, 1 to 4 points.
    static let lineWidthKey = "visualizer.lineWidth"
    static let lineWidth = 2.0
    /// The spectrum's bars: 16, 32 or 48.
    static let barsKey = "visualizer.bars"
    static let bars = 32
    static let segmentedKey = "visualizer.segmented"
    static let segmented = true
    static let spectrumScanlinesKey = "visualizer.spectrum.scanlines"
    static let spectrumScanlines = true
    /// Frames a second, for both visualizers: 60, or the screen's most if lower; 30, or 120 where the screen can.
    static let frameRateKey = "visualizer.frameRate"
    @MainActor static var frameRate: Int { min(60, maxFrameRate) }
    @MainActor static var frameRates: [Int] { [30, 60, 120].filter { $0 <= maxFrameRate } }
    @MainActor private static var maxFrameRate: Int {
        #if os(iOS)
            let screen = UIApplication.shared.connectedScenes.lazy.compactMap { ($0 as? UIWindowScene)?.screen }.first
            return screen?.maximumFramesPerSecond ?? 60
        #else
            return NSScreen.main?.maximumFramesPerSecond ?? 60
        #endif
    }
    /// How quiet a band can be and still show above a stub, in dB below full scale: 40 to 80.
    static let sensitivityKey = "visualizer.sensitivity"
    static let sensitivity = 60.0
}

/// What every visualizer shares (plan D24): a black square in the cover's place, redrawn every frame on the GPU with the
/// playing item's samples at the player's position, under the phosphor (Phosphor.metal) with the glow and scanlines
/// each one asks for. Frozen while paused. The tap copies samples only while one (or a playing mark) is shown. A new visualizer is a
/// `draw` function.
struct Visualizer: View {
    let engine: AVQueuePlayerEngine
    let isPlaying: Bool
    /// What VoiceOver reads, e.g. "Oscilloscope".
    let label: LocalizedStringKey
    /// The phosphor's glow, 0 (none) to 1.
    var glow = 0.0
    var scanlines = false
    /// Draws one frame: the item's samples (nil before the first track) and the position, in seconds.
    let draw: (inout GraphicsContext, CGSize, AudioTap?, TimeInterval) -> Void
    /// How far the glow reaches, in points: a visualizer keeps this much room at its edges.
    static let glowRadius: CGFloat = 8
    /// The scanlines' spacing, in points.
    static let scanlinePeriod: CGFloat = 3
    @AppStorage(VisualizerStyle.frameRateKey) private var frameRate = VisualizerStyle.frameRate

    var body: some View {
        TimelineView(.animation(minimumInterval: 1 / Double(frameRate), paused: !isPlaying)) { _ in
            let tap = engine.tap
            let time = engine.elapsed
            Canvas { context, size in draw(&context, size, tap, time) }
        }
        .layerEffect(
            ShaderLibrary.phosphor(
                .float(Self.glowRadius), .float(glow), .float(scanlines ? Self.scanlinePeriod : 0)),
            maxSampleOffset: CGSize(width: Self.glowRadius, height: Self.glowRadius),
            isEnabled: glow > 0 || scanlines
        )
        .aspectRatio(1, contentMode: .fit)
        .background(.black, in: .rect(cornerRadius: 12))
        .onAppear { AudioTap.reading(true) }
        .onDisappear { AudioTap.reading(false) }
        .accessibilityElement()
        .accessibilityLabel(label)
    }
}

/// The waveform at the player's position, in the accent color, held still on a steady tone by the trace's trigger; a
/// flat line while there are no samples there (just after a seek, or as it appears).
struct Oscilloscope: View {
    let engine: AVQueuePlayerEngine
    let isPlaying: Bool
    /// Seconds of sound across the width: ~21 ms shows a few periods of a voice or a bass line.
    var duration: TimeInterval = 0.021
    @AppStorage(Accent.key) private var accent = Accent.red
    /// How much the wave is magnified. It saturates softly toward the edges (`tanh`), so it never leaves the square.
    @AppStorage(VisualizerStyle.waveSizeKey) private var gain = VisualizerStyle.waveSize
    @AppStorage(VisualizerStyle.lineWidthKey) private var lineWidth = VisualizerStyle.lineWidth
    @AppStorage(VisualizerStyle.glowKey) private var glow = VisualizerStyle.glow
    @AppStorage(VisualizerStyle.oscilloscopeScanlinesKey) private var scanlines =
        VisualizerStyle.oscilloscopeScanlines

    var body: some View {
        Visualizer(engine: engine, isPlaying: isPlaying, label: "Oscilloscope", glow: glow, scanlines: scanlines) {
            context, size, tap, time in
            let trace = tap?.trace(endingAt: time, duration: duration) ?? []
            let middle = size.height / 2
            let height = middle - Visualizer.glowRadius - lineWidth  // room for the glow at the top and the bottom
            var path = Path()
            path.move(to: CGPoint(x: 0, y: middle))
            if trace.count > 1 {
                let step = size.width / CGFloat(trace.count - 1)
                for (index, sample) in trace.enumerated() {
                    path.addLine(
                        to: CGPoint(x: CGFloat(index) * step, y: middle - height * CGFloat(tanh(Float(gain) * sample))))
                }
            } else {
                path.addLine(to: CGPoint(x: size.width, y: middle))
            }
            context.stroke(path, with: .color(accent.color), lineWidth: lineWidth)
        }
    }
}

/// The spectrum, as bars from the bass to the treble that rise at once and fall slowly, lit as the meters of old
/// hi-fi: green, then yellow, red at the top. Not the accent: here the color says how loud. Segmented, the bars are
/// stacks of rounded segments that light whole. Low while there are no samples at the player's position.
struct SpectrumAnalyzer: View {
    let engine: AVQueuePlayerEngine
    let isPlaying: Bool
    /// The level at a bar's full height, in dB; the bottom is the sensitivity below 0 dB.
    var top: Float = -10
    /// How many segments make a bar's full height.
    var segments = 24
    /// The space between bars, and between segments, as a share of each one's slot.
    var gap: CGFloat = 0.25
    @AppStorage(VisualizerStyle.barsKey) private var bands = VisualizerStyle.bars
    @AppStorage(VisualizerStyle.segmentedKey) private var segmented = VisualizerStyle.segmented
    @AppStorage(VisualizerStyle.sensitivityKey) private var sensitivity = VisualizerStyle.sensitivity
    @AppStorage(VisualizerStyle.spectrumScanlinesKey) private var scanlines = VisualizerStyle.spectrumScanlines
    // ponytail: at 2,048 samples a bin is ~23 Hz wide, so the lowest bars share a bin and move together; a longer FFT
    // for the bass would split them.
    @State private var spectrum = Spectrum(bands: VisualizerStyle.bars)
    /// Green in the lower third, yellow by the middle, red in the top fifth.
    private static let colors = Gradient(stops: [
        .init(color: .green, location: 0.3), .init(color: .yellow, location: 0.55), .init(color: .red, location: 0.8),
    ])

    var body: some View {
        Visualizer(engine: engine, isPlaying: isPlaying, label: "Spectrum", scanlines: scanlines) {
            context, size, tap, time in
            // The bars fall by the track's clock, which stands still while paused, as the drawing does.
            let levels = spectrum.levels(from: tap, at: time, now: time)
            let inset = max(size.width / 16, Visualizer.glowRadius)  // room for the glow
            let slot = (size.width - 2 * inset) / CGFloat(levels.count)
            let bottom = size.height - inset
            let pitch = (bottom - inset) / CGFloat(segments)
            let floor = -Float(sensitivity)
            // The lit segments only, in one path: a single fill, cheaper than masking the bars every frame.
            var bars = Path()
            for (index, level) in levels.enumerated() {
                let share = min(max((level - floor) / (top - floor), 0), 1)
                let x = inset + (CGFloat(index) + gap / 2) * slot
                let width = slot * (1 - gap)
                if segmented {
                    let segment = CGSize(width: width, height: pitch * (1 - gap))
                    for lit in 0..<max(Int((share * Float(segments)).rounded()), 1) {  // at least a stub
                        let y = bottom - CGFloat(lit + 1) * pitch + pitch * gap / 2
                        bars.addRoundedRect(
                            in: CGRect(origin: CGPoint(x: x, y: y), size: segment),
                            cornerSize: CGSize(width: segment.height / 2, height: segment.height / 2))
                    }
                } else {
                    let height = max(CGFloat(share) * (bottom - inset), 2)
                    bars.addRect(CGRect(x: x, y: bottom - height, width: width, height: height))
                }
            }
            // One gradient over the whole height, so a bar turns yellow, then red, only as it gets that high.
            context.fill(
                bars,
                with: .linearGradient(
                    Self.colors, startPoint: CGPoint(x: 0, y: bottom), endPoint: CGPoint(x: 0, y: inset)))
        }
        .onChange(of: bands, initial: true) { if spectrum.bandCount != bands { spectrum = Spectrum(bands: bands) } }
    }
}

/// Settings → Visualizer: each visualizer lives over its own settings, so a change shows as it's made, even on a small
/// screen scrolled down to the spectrum's.
struct VisualizerSettings: View {
    @Environment(AppDelegate.self) private var app
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AppStorage(VisualizerStyle.glowKey) private var glow = VisualizerStyle.glow
    @AppStorage(VisualizerStyle.oscilloscopeScanlinesKey) private var oscilloscopeScanlines =
        VisualizerStyle.oscilloscopeScanlines
    @AppStorage(VisualizerStyle.spectrumScanlinesKey) private var spectrumScanlines = VisualizerStyle.spectrumScanlines
    @AppStorage(VisualizerStyle.waveSizeKey) private var waveSize = VisualizerStyle.waveSize
    @AppStorage(VisualizerStyle.lineWidthKey) private var lineWidth = VisualizerStyle.lineWidth
    @AppStorage(VisualizerStyle.barsKey) private var bars = VisualizerStyle.bars
    @AppStorage(VisualizerStyle.segmentedKey) private var segmented = VisualizerStyle.segmented
    @AppStorage(VisualizerStyle.sensitivityKey) private var sensitivity = VisualizerStyle.sensitivity
    @AppStorage(VisualizerStyle.frameRateKey) private var frameRate = VisualizerStyle.frameRate

    var body: some View {
        // The engine to preview with, unless there's nothing to draw.
        let engine = app.engine.flatMap { reduceMotion || $0.isOnAirPlay ? nil : $0 }
        let isPlaying = app.player?.isPlaying ?? false
        Form {
            Section {
                Picker("Frame Rate", selection: $frameRate) {
                    ForEach(VisualizerStyle.frameRates, id: \.self) { Text("\($0) fps") }
                }
            }
            Section {
                if let engine { preview(Oscilloscope(engine: engine, isPlaying: isPlaying)) }
                // Folded by default: the screen opens on the visualizers, and one opened alone keeps its preview in view.
                DisclosureGroup("Customize") {
                    slider(
                        "Wave Size", value: $waveSize, in: VisualizerStyle.waveSizes, standard: VisualizerStyle.waveSize
                    )
                    slider("Line Width", value: $lineWidth, in: 1...4, standard: VisualizerStyle.lineWidth)
                    slider("Glow", value: $glow, in: 0...1, standard: VisualizerStyle.glow)
                    Toggle("Scanlines", isOn: $oscilloscopeScanlines)
                }
            } header: {
                Text("Oscilloscope")
            } footer: {
                // About both previews, so under the first.
                if let hint = hint(isPlaying: isPlaying) { Text(hint) }
            }
            Section("Spectrum") {
                if let engine { preview(SpectrumAnalyzer(engine: engine, isPlaying: isPlaying)) }
                DisclosureGroup("Customize") {
                    Picker("Bars", selection: $bars) {
                        ForEach([16, 32, 48], id: \.self) { Text("\($0)") }
                    }
                    Toggle("Segmented Bars", isOn: $segmented)
                    Toggle("Scanlines", isOn: $spectrumScanlines)
                    slider("Sensitivity", value: $sensitivity, in: 40...80, standard: VisualizerStyle.sensitivity)
                }
            }
        }
        .navigationTitle("Visualizer")
    }

    /// Why the previews are missing or still.
    private func hint(isPlaying: Bool) -> LocalizedStringKey? {
        if reduceMotion { return "Off with Reduce Motion." }
        if app.engine?.isOnAirPlay == true { return "Off over AirPlay." }
        return isPlaying ? nil : "Play something to see it."
    }

    /// A visualizer, small enough to leave room for its settings under it.
    private func preview(_ visualizer: some View) -> some View {
        visualizer.frame(height: 200).frame(maxWidth: .infinity)
    }

    /// A slider under its label, so a long label (in any language) leaves the slider its width. The `standard` value
    /// (the default) sits in the middle, each half running evenly to its end of `range`; the slider holds there while
    /// the finger stays within `Self.detent` of it, with a tap felt on the way in, so the default is easy to find again.
    /// `standard` must lie strictly inside `range`.
    private func slider(
        _ title: LocalizedStringKey, value: Binding<Double>, in range: ClosedRange<Double>, standard: Double
    ) -> some View {
        let (low, high) = (standard - range.lowerBound, range.upperBound - standard)
        let position = Binding {  // 0 to 1, the default at 0.5
            let value = value.wrappedValue
            return value < standard ? 0.5 * (value - range.lowerBound) / low : 0.5 + 0.5 * (value - standard) / high
        } set: { position in
            value.wrappedValue =
                abs(position - 0.5) <= Self.detent
                ? standard
                : position < 0.5 ? range.lowerBound + 2 * position * low : standard + 2 * (position - 0.5) * high
        }
        return VStack(alignment: .leading) {
            Text(title).accessibilityHidden(true)  // the slider reads it
            Slider(value: position, in: 0...1) { Text(title) }
                .accessibilityValue(Text(value.wrappedValue, format: .number.precision(.fractionLength(0...2))))
        }
        .sensoryFeedback(.impact(weight: .light), trigger: value.wrappedValue == standard) { _, isStandard in
            isStandard
        }
    }

    /// How far on either side of the middle a slider holds at its default, as a share of its length.
    private static let detent = 0.075
}
