import Testing

@testable import SalemCore

@Test(arguments: [
    ("-7.20 dB", -7.2), ("+3.10 dB", 3.1), ("7.68 dB", 7.68), ("-7.2", -7.2), ("-7,20 dB", -7.2),
    (" -1.11 DB ", -1.11), ("-3.00 dB\r\n", -3), ("\u{2212}2.5 dB", -2.5),
])
func readsDecibels(text: String, expected: Double) {
    #expect(ReplayGain.decibels(text) == expected)
}

@Test(arguments: ["", "dB", "loud", "nan", "inf dB", "-200 dB", "-1e3"])
func ignoresUnreadableGains(text: String) {
    #expect(ReplayGain.decibels(text) == nil)
}

/// What rsgain writes: FLAC Vorbis comments, and M4A freeform atoms, both stored under the same names.
@Test func readsRsgainTags() {
    let gain = ReplayGain(tags: [
        "REPLAYGAIN_TRACK_GAIN": ["-6.10 dB"], "REPLAYGAIN_TRACK_PEAK": ["0.988"],
        "REPLAYGAIN_ALBUM_GAIN": ["-7.71 dB"], "REPLAYGAIN_ALBUM_PEAK": ["1.000"],
    ])
    #expect(gain == ReplayGain(track: -6.1, album: -7.71))
}

@Test func readsHydrogenaudioAtoms() {
    let gain = ReplayGain(tags: ["ORG.HYDROGENAUDIO.REPLAYGAIN.REPLAYGAIN_TRACK_GAIN": ["-3.00 dB"]])
    #expect(gain == ReplayGain(track: -3))
}

@Test func attenuatesOnly() {
    #expect(abs(ReplayGain(track: -6.0206).volume(.track) - 0.5) < 0.0001)
    #expect(abs(ReplayGain(track: -20).volume(.track) - 0.1) < 0.0001)
    #expect(ReplayGain(track: 7.68).volume(.track) == 1)
    #expect(ReplayGain(track: 0).volume(.track) == 1)
}

@Test func choosesTheGainByMode() {
    let gain = ReplayGain(track: -20, album: -6.0206)
    #expect(abs(gain.volume(.track) - 0.1) < 0.0001)
    #expect(abs(gain.volume(.album) - 0.5) < 0.0001)
}

@Test func fallsBackToTheOtherGainThenFullVolume() {
    #expect(abs(ReplayGain(track: -20).volume(.album) - 0.1) < 0.0001)
    #expect(abs(ReplayGain(album: -20).volume(.track) - 0.1) < 0.0001)
    #expect(ReplayGain(track: -20).gain(.album)?.mode == .track)
    #expect(ReplayGain(tags: [:]).gain(.track) == nil)
    #expect(ReplayGain(tags: [:]).volume(.album) == 1)
    #expect(ReplayGain(tags: ["REPLAYGAIN_TRACK_GAIN": ["loud"]]).volume(.track) == 1)
}
