import Foundation
import Testing

@testable import SalemPlayback

/// The visualizer's analysis on generated tones, at 48 kHz (D24).
struct SpectrumTests {
    /// `size` samples of a sine `amplitude` high at `bin`'s centre frequency, or silence.
    func tone(bin: Int, amplitude: Float = 0.5) -> [Float] {
        (0..<Spectrum.size).map { amplitude * sin(2 * .pi * Float(bin * $0) / Float(Spectrum.size)) }
    }

    /// A pure tone reads its own level in its band (half of full scale: −6 dB); two bands away and more, it's not seen.
    @Test func aToneLightsItsBand() throws {
        let spectrum = Spectrum(bands: 32, tilt: 0)
        let levels = spectrum.levels(of: tone(bin: 43), sampleRate: 48_000, at: 0)  // 1,008 Hz
        let band = try #require(levels.indices.max { levels[$0] < levels[$1] })
        #expect(Spectrum.ranges(bands: 32, sampleRate: 48_000)[band].contains(43))
        #expect(abs(levels[band] + 6.02) < 0.1)
        #expect(levels.indices.filter { abs($0 - band) > 1 }.allSatisfy { levels[$0] < -60 })
    }

    /// When the tone stops, its band falls 40 dB a second; when it's back, it rises at once.
    @Test func bandsFallSlowlyAndRiseAtOnce() throws {
        let spectrum = Spectrum(bands: 32, tilt: 0)
        let band = try #require(Spectrum.ranges(bands: 32, sampleRate: 48_000).firstIndex { $0.contains(43) })
        _ = spectrum.levels(of: tone(bin: 43), sampleRate: 48_000, at: 5)
        let fallen = spectrum.levels(of: tone(bin: 43, amplitude: 0), sampleRate: 48_000, at: 5.1)
        #expect(abs(fallen[band] + 10.02) < 0.1)
        #expect(fallen.indices.filter { abs($0 - band) > 1 }.allSatisfy { fallen[$0] < -60 })
        let back = spectrum.levels(of: tone(bin: 43), sampleRate: 48_000, at: 5.2)
        #expect(abs(back[band] + 6.02) < 0.1)
    }

    /// The tilt lifts the treble against the bass: two tones as loud, 4 octaves apart (258 Hz and 4 kHz), read 4.5 dB an
    /// octave apart, within a band's width.
    @Test func tiltLiftsTheTreble() throws {
        let loudest = { (bin: Int) in
            Spectrum(bands: 32).levels(of: tone(bin: bin), sampleRate: 48_000, at: 0).max() ?? 0
        }
        #expect(abs(loudest(171) - loudest(11) - 4.5 * log2(171 / 11)) < 1.5)
    }

    /// With no tap (or no samples at the position), every band reads silence.
    @Test func noSamplesReadSilence() {
        #expect(Spectrum(bands: 4).levels(from: nil, at: 1, now: 0) == [Float](repeating: Spectrum.floor, count: 4))
    }

    /// Every band has bins, in order, from 40 Hz to below the Nyquist frequency, at the usual sample rates.
    @Test func bandsCoverTheRange() {
        for rate in [44_100, 48_000, 96_000, 192_000] {
            let ranges = Spectrum.ranges(bands: 32, sampleRate: rate)
            #expect(ranges.allSatisfy { !$0.isEmpty && $0.lowerBound >= 1 && $0.upperBound <= Spectrum.size / 2 })
            #expect(zip(ranges, ranges.dropFirst()).allSatisfy { $0.lowerBound <= $1.lowerBound })
        }
    }
}
