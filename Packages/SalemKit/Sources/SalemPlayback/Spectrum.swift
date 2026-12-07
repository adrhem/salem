import Accelerate

/// The visualizer's analysis (plan D24): the level of each of `bandCount` log-spaced frequency bands, in dB, from the
/// `size` samples at the player's position. A Hann window, then a real FFT (vDSP); each band takes its loudest bin, so
/// a pure tone reads its own level (a full-scale sine is 0 dB), before the `tilt`. Bands rise at once and fall at `fall` dB a second, as
/// in the classic desktop players. A class: it keeps what it showed, so a view holds one in `@State`. Cheap to create
/// (SwiftUI creates a view's `@State` value on every init and keeps only the first): the FFT is set up on first use.
public final class Spectrum {
    /// Samples per analysis: ~43 ms at 48 kHz, in bins ~23 Hz wide.
    public static let size = 2_048
    /// How fast a band falls when the music gets quieter, in dB a second.
    static let fall: Float = 40
    /// The quietest level reported, in dB: silence.
    public static let floor: Float = -100
    /// The frequencies drawn, in Hz; the top comes down to the Nyquist frequency at low sample rates.
    static let frequencies = 40.0...16_000.0

    public let bandCount: Int
    /// dB an octave added above 1 kHz, and taken off below. Music has less energy the higher it goes, so with none the
    /// treble barely moves: 4.5 evens out a typical mix. 0 reads the levels as they are.
    public let tilt: Float
    private lazy var fft = vDSP.FFT(log2n: 11, radix: .radix2, ofType: DSPSplitComplex.self)!  // 2^11 = size
    private static let window = vDSP.window(
        ofType: Float.self, usingSequence: .hanningDenormalized, count: size, isHalfWindow: false)
    /// Each band's bins and tilt, for the sample rate they were computed at.
    private var bins: (sampleRate: Int, ranges: [Range<Int>], tilts: [Float])?
    private var shown: [Float] = []
    private var lastCall: TimeInterval?

    public init(bands: Int, tilt: Float = 4.5) {
        bandCount = bands
        self.tilt = tilt
    }

    /// The bands' levels for `samples` (`size` of them, mono, at `sampleRate`), at `now` (seconds on a steady clock,
    /// e.g. the frame's date): bands fall for the time since the last call.
    public func levels(of samples: [Float], sampleRate: Int, at now: TimeInterval) -> [Float] {
        let elapsed = max(0, now - (lastCall ?? now))
        lastCall = now
        precondition(samples.count == Self.size)
        if bins?.sampleRate != sampleRate {
            let ranges = Self.ranges(bands: bandCount, sampleRate: sampleRate)
            let width = Double(sampleRate) / Double(Self.size)
            // A band's centre (between its first and last bin, on a log scale) in octaves from 1 kHz.
            let octaves = ranges.map { log2(sqrt(Double($0.lowerBound * $0.upperBound)) * width / 1_000) }
            bins = (sampleRate, ranges, octaves.map { tilt * Float($0) })
        }
        let magnitudes = magnitudes(vDSP.multiply(samples, Self.window))
        let levels = zip(bins?.ranges ?? [], bins?.tilts ?? []).map { range, tilt in
            // A sine of amplitude A at a bin's centre reads A·size/2 there: Hann halves it, the real FFT doubles it.
            let amplitude = (magnitudes[range].max() ?? 0) * 2 / Float(Self.size)
            return max(20 * log10(amplitude) + tilt, Self.floor)
        }
        let fallen = Float(elapsed) * Self.fall
        shown = shown.count == levels.count ? zip(levels, shown).map { max($0, $1 - fallen) } : levels
        return shown
    }

    /// The bands for the `size` samples that end at `time` in the track, read from `tap`: silence where it has none
    /// (no tap, or not decoded there yet). `now` as in `levels(of:sampleRate:at:)`.
    public func levels(from tap: AudioTap?, at time: TimeInterval, now: TimeInterval) -> [Float] {
        let rate = tap?.sampleRate ?? 0
        let samples = tap?.samples(endingAt: time, count: Self.size) ?? [Float](repeating: 0, count: Self.size)
        return levels(of: samples, sampleRate: rate > 0 ? rate : 48_000, at: now)
    }

    /// Each bin's magnitude, from DC to just below the Nyquist frequency.
    private func magnitudes(_ samples: [Float]) -> [Float] {
        let half = Self.size / 2
        var real = [Float](repeating: 0, count: half)
        var imaginary = [Float](repeating: 0, count: half)
        var magnitudes = [Float](repeating: 0, count: half)
        real.withUnsafeMutableBufferPointer { real in
            imaginary.withUnsafeMutableBufferPointer { imaginary in
                guard let realp = real.baseAddress, let imagp = imaginary.baseAddress else { return }
                var split = DSPSplitComplex(realp: realp, imagp: imagp)
                // The real FFT takes the samples as `half` complex numbers: even ones real, odd ones imaginary.
                samples.withUnsafeBytes { bytes in
                    guard let pairs = bytes.bindMemory(to: DSPComplex.self).baseAddress else { return }
                    vDSP_ctoz(pairs, 2, &split, 1, vDSP_Length(half))
                }
                fft.forward(input: split, output: &split)
                vDSP.absolute(split, result: &magnitudes)
            }
        }
        return magnitudes
    }

    /// The bins whose centres fall in each band. A narrow band at the bottom, with no centre in it, takes the next bin.
    static func ranges(bands: Int, sampleRate: Int) -> [Range<Int>] {
        let width = Double(sampleRate) / Double(size)
        let low = frequencies.lowerBound
        let high = min(frequencies.upperBound, Double(sampleRate) / 2 - width)
        let edge = { (band: Int) in low * pow(high / low, Double(band) / Double(bands)) / width }
        return (0..<bands).map { band in
            let first = Int(edge(band).rounded(.up))
            return first..<max(first + 1, Int(edge(band + 1).rounded(.up)))
        }
    }
}
