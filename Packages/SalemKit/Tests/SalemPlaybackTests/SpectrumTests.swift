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
        var spectrum = Spectrum(bands: 32)
        let levels = spectrum.levels(of: tone(bin: 43), sampleRate: 48_000, after: 0)  // 1,008 Hz
        let band = try #require(levels.indices.max { levels[$0] < levels[$1] })
        #expect(Spectrum.ranges(bands: 32, sampleRate: 48_000)[band].contains(43))
        #expect(abs(levels[band] + 6.02) < 0.1)
        #expect(levels.indices.filter { abs($0 - band) > 1 }.allSatisfy { levels[$0] < -60 })
    }

    /// When the tone stops, its band falls 40 dB a second; when it's back, it rises at once.
    @Test func bandsFallSlowlyAndRiseAtOnce() throws {
        var spectrum = Spectrum(bands: 32)
        let band = try #require(Spectrum.ranges(bands: 32, sampleRate: 48_000).firstIndex { $0.contains(43) })
        _ = spectrum.levels(of: tone(bin: 43), sampleRate: 48_000, after: 0)
        let fallen = spectrum.levels(of: tone(bin: 43, amplitude: 0), sampleRate: 48_000, after: 0.1)
        #expect(abs(fallen[band] + 10.02) < 0.1)
        #expect(fallen.indices.filter { abs($0 - band) > 1 }.allSatisfy { fallen[$0] < -60 })
        let back = spectrum.levels(of: tone(bin: 43), sampleRate: 48_000, after: 0.1)
        #expect(abs(back[band] + 6.02) < 0.1)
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
