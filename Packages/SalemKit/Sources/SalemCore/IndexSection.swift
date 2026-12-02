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
    /// A leading space isn't skipped: names sort by it too (before digits), so it goes under "#".
    public init(_ name: String) {
        guard let first = name.first else {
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

    /// The first of `items` in each section, `name` giving each item's: where the index jumps to. `items` come sorted
    /// by that name.
    public static func firsts<Item: Identifiable>(of items: [Item], name: (Item) -> String) -> [IndexSection: Item.ID] {
        var firsts: [IndexSection: Item.ID] = [:]
        for item in items {
            let section = IndexSection(name(item))
            if firsts[section] == nil { firsts[section] = item.id }
        }
        return firsts
    }

    /// `items` in their sections, `name` giving each item's, in index order ("#", A–Z, other scripts); each section
    /// keeps the order its items came in.
    public static func grouped<Item>(_ items: [Item], name: (Item) -> String) -> [(
        section: IndexSection, items: [Item]
    )] {
        let groups = Dictionary(grouping: items) { IndexSection(name($0)) }
        return all.compactMap { section in groups[section].map { (section, $0) } }
    }
}
