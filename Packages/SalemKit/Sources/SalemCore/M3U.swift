import Foundation

/// A playlist file (`.m3u`, `.m3u8`) imported on the Mac as a custom playlist: the files it lists, in order, matched
/// to the paths of the music imported with it.
public enum M3U {
    public static let fileExtensions: Set<String> = ["m3u", "m3u8"]

    /// The files `data` lists, in order: every line but blank ones and `#` directives (`#EXTINF`). UTF-8 (`.m3u8`, and
    /// most `.m3u` today), else Latin-1, as older `.m3u` files are; `file://` URLs become paths, Windows' `\` a `/`.
    public static func entries(in data: Data) -> [String] {
        let text =
            String(data: data, encoding: .utf8) ?? String(String.UnicodeScalarView(data.map(Unicode.Scalar.init)))
        return text.split(whereSeparator: \.isNewline).compactMap { line in
            let line = line.trimmingCharacters(in: .whitespaces.union(["\u{FEFF}"]))
            guard !line.isEmpty, !line.hasPrefix("#") else { return nil }
            if line.hasPrefix("file://"), let url = URL(string: line) { return url.path(percentEncoded: false) }
            return line.replacingOccurrences(of: "\\", with: "/")
        }
    }

    /// For each entry, the one of `paths` it names, or nil: the path with the most trailing components in common, at
    /// least `minimum` (1, the file's name), case and Unicode form aside; nil when two paths tie for it, rather than a
    /// guess. Only the end is compared: an entry is absolute, or relative to where the playlist was, never to where its
    /// music is now.
    public static func match(_ entries: [String], among paths: [String], minimum: Int = 1) -> [String?] {
        let byName = Dictionary(grouping: paths) { components($0).last ?? "" }
        return entries.map { entry in
            let wanted = components(entry)
            var best: (path: String?, common: Int) = (nil, minimum - 1)
            for path in byName[wanted.last ?? ""] ?? [] {
                let common = zip(wanted.reversed(), components(path).reversed()).prefix { $0 == $1 }.count
                if common > best.common {
                    best = (path, common)
                } else if common == best.common {
                    best.path = nil  // a tie
                }
            }
            return best.path
        }
    }

    private static func components(_ path: String) -> [String] {
        path.precomposedStringWithCanonicalMapping.lowercased().split(separator: "/").map(String.init)
            .filter { $0 != "." && $0 != ".." }
    }
}
