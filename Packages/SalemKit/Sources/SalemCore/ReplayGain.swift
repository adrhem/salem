import Foundation

/// A track's ReplayGain as tagged upstream, e.g. by rsgain (plan D12): how many dB to turn it up or down so tracks
/// (or whole albums) play at the same loudness. Salem only attenuates: a positive gain plays at full volume.
public struct ReplayGain: Equatable, Sendable {
    /// dB; nil when untagged or unreadable.
    public var track: Double?
    public var album: Double?

    public enum Mode: Sendable {
        /// Each track on its own: shuffle, or tracks from many albums.
        case track
        /// One gain for a whole album, so its quiet and loud songs keep their difference: an album in order.
        case album
    }

    public init(track: Double? = nil, album: Double? = nil) {
        self.track = track
        self.album = album
    }

    /// Reads the tags as Salem stores them (uppercase Vorbis comment names). Most taggers use `REPLAYGAIN_*`; some
    /// write M4A freeform atoms under `org.hydrogenaudio.replaygain` instead of `com.apple.iTunes`.
    public init(tags: [String: [String]]) {
        func gain(_ name: String) -> Double? {
            Self.decibels(tags[name]?.first) ?? Self.decibels(tags["ORG.HYDROGENAUDIO.REPLAYGAIN." + name]?.first)
        }
        self.init(track: gain("REPLAYGAIN_TRACK_GAIN"), album: gain("REPLAYGAIN_ALBUM_GAIN"))
    }

    /// The gain to play at in `mode`, or the other one when that's missing, with the mode it's from; nil untagged.
    public func gain(_ mode: Mode) -> (decibels: Double, mode: Mode)? {
        switch (mode, track, album) {
        case (.track, let track?, _), (.album, let track?, nil): (track, .track)
        case (_, _, let album?): (album, .album)
        default: nil
        }
    }

    /// The linear volume to play at (0…1, what `AVAudioMix` takes): `gain(mode)`, full volume without one. No
    /// preamp: positive gains are dropped rather than made room for.
    public func volume(_ mode: Mode) -> Float {
        guard let gain = gain(mode) else { return 1 }
        return Float(min(1, pow(10, gain.decibels / 20)))
    }

    /// "-7.20 dB", "+3.1 dB", "7.68 dB" (rsgain writes no plus sign), "-7.2", "-7,20 dB" (a comma from some locales).
    /// Beyond ±51 dB, the range ReplayGain defines, a value is garbled: it would play a track silent.
    static func decibels(_ text: String?) -> Double? {
        guard let text else { return nil }
        let number = text.replacingOccurrences(of: "db", with: "", options: .caseInsensitive)
            .replacingOccurrences(of: ",", with: ".")
            .replacingOccurrences(of: "\u{2212}", with: "-")  // the typographic minus sign
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Double(number).flatMap { abs($0) <= 51 ? $0 : nil }
    }
}
