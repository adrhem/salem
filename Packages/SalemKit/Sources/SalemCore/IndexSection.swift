import Foundation

/// Where a name goes in the library's A–Z index: its first letter without accent or case ("Éxitos" under E), "#" for a
/// digit or a symbol, and one last group for the scripts with no A–Z (Cyrillic, Greek, Japanese…). In that order, the
/// order names sort in.
public enum IndexSection: Hashable, Sendable {
    case number
    case letter(Character)
    case otherScript

    /// "#", A to Z, then the other scripts.
    public static let all: [IndexSection] =
        [.number] + "ABCDEFGHIJKLMNOPQRSTUVWXYZ".map(IndexSection.letter) + [.otherScript]

    // ponytail: Latin letters outside A–Z even without their accent (Æ, Ø, Þ) go under "#", and every non-Latin
    // script shares one group. Sort tags (ALBUMARTISTSORT) or a transliteration would place them better.
    public init(_ name: String) {
        guard let first = name.first(where: { !$0.isWhitespace }) else {
            self = .number
            return
        }
        let folded = String(first).folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .uppercased()
        if folded.count == 1, let letter = folded.first, letter.isASCII, letter.isLetter {
            self = .letter(letter)
        } else if first.isLetter, let scalar = first.unicodeScalars.first, scalar.value >= 0x370 {  // past Latin
            self = .otherScript
        } else {
            self = .number
        }
    }
}
