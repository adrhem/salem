import Foundation

/// A track's embedded lyrics (plan D27): synced when their lines carry LRC timestamps, else plain text.
public enum Lyrics: Equatable, Sendable {
    /// In time order. A line may be empty: an instrumental break.
    case synced([Line])
    case plain(String)

    public struct Line: Equatable, Sendable {
        /// Seconds from the track's start.
        public var time: TimeInterval
        public var text: String

        public init(time: TimeInterval, text: String) {
            self.time = time
            self.text = text
        }
    }

    /// From a track's tags: `LYRICS`, else `UNSYNCEDLYRICS` (both FLAC's names; M4A's `©lyr` and ID3's `USLT` are read
    /// as `LYRICS`). Nil when there are none.
    public init?(tags: [String: [String]]) {
        let text = (tags["LYRICS"] ?? []).first { !$0.isBlank } ?? (tags["UNSYNCEDLYRICS"] ?? []).first { !$0.isBlank }
        guard let text else { return nil }
        self.init(text)
    }

    /// Lines stamped `[mm:ss.xx]` (one or more stamps each; `[mm:ss]` and milliseconds too) make synced lyrics; the
    /// rest of such a text is dropped, ID tags (`[ar:...]`) included, but `[offset:±ms]` moves every line earlier
    /// (+) or later (−). Enhanced LRC's word stamps (`<mm:ss.xx>`) are removed. Text with no stamped line is plain.
    public init(_ text: String) {
        var lines: [Line] = []
        var offset: TimeInterval = 0
        for raw in text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            var rest = raw.drop { $0 == " " || $0 == "\t" }
            var times: [TimeInterval] = []
            while rest.first == "[", let close = rest.firstIndex(of: "]") {
                let tag = rest[rest.index(after: rest.startIndex)..<close]
                if let time = Self.time(tag) {
                    times.append(time)
                } else if tag.lowercased().hasPrefix("offset:"), let ms = Double(tag.dropFirst(7).trimmed) {
                    offset = ms / 1000
                }
                rest = rest[rest.index(after: close)...]
            }
            let words = rest.replacing(/<\d+:\d+(?:[.:]\d+)?>/, with: "").trimmed
            lines += times.map { Line(time: $0, text: words) }
        }
        if lines.isEmpty {
            self = .plain(text.trimmed)
        } else {
            for index in lines.indices { lines[index].time = max(0, lines[index].time - offset) }
            // Stable, so lines sharing a time keep the text's order.
            self = .synced(
                lines.enumerated().sorted { ($0.element.time, $0.offset) < ($1.element.time, $1.offset) }
                    .map(\.element))
        }
    }

    /// The line playing at `time`: the last one that started by then. Nil before the first, and for plain lyrics.
    public func line(at time: TimeInterval) -> Int? {
        guard case .synced(let lines) = self else { return nil }
        return lines.lastIndex { $0.time <= time }
    }

    /// `mm:ss`, `mm:ss.xx` or `mm:ss.xxx` (a colon before the fraction too, as some tools write) in seconds.
    private static func time(_ stamp: Substring) -> TimeInterval? {
        guard let match = stamp.wholeMatch(of: /(\d+):(\d{1,2})(?:[.:](\d{1,3}))?/),
            let minutes = Double(match.1), let seconds = Double(match.2)
        else { return nil }
        let fraction = match.3.map { Double("0." + $0) ?? 0 } ?? 0
        return minutes * 60 + seconds + fraction
    }
}

extension StringProtocol {
    fileprivate var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    fileprivate var isBlank: Bool { allSatisfy(\.isWhitespace) }
}
