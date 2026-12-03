import Testing

@testable import SalemCore

struct IndexSectionTests {
    @Test func namesGoUnderTheirFirstLetterWithoutAccentOrCase() {
        #expect(IndexSection("abba") == .letter("A"))
        #expect(IndexSection("Éxitos") == .letter("E"))
        #expect(IndexSection("ñu") == .letter("N"))
    }

    @Test func digitsAndSymbolsGoUnderNumberAndOtherScriptsLast() {
        for name in ["2Pac", "(What's the Story)", "", " Foo", "Ørkenen"] { #expect(IndexSection(name) == .number) }
        for name in ["Кино", "ゆらゆら帝国", "坂本龍一", "Ελλάδα"] { #expect(IndexSection(name) == .otherScript) }
    }

    /// The index must run in the order names sort in, or a letter would jump to the wrong place in the list.
    @Test func sectionsFollowTheLibrarysSortOrder() {
        let names = [
            "Zed", "abba", "Éxitos", "2Pac", "(What)", " Foo", "Кино", "ゆら", "Ελλάδα", "beta", "Ñu", "10cc", "Mañana",
        ].sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let positions = names.map { IndexSection.all.firstIndex(of: IndexSection($0))! }
        #expect(positions == positions.sorted(), "\(names)")
    }

    @Test func eachSectionLeadsToItsFirstItem() {
        struct Item: Identifiable {
            let id: Int
            let name: String
        }
        let items = [
            Item(id: 1, name: "2Pac"), Item(id: 2, name: "Abba"), Item(id: 3, name: "ac"), Item(id: 4, name: "Bo"),
        ]
        #expect(IndexSection.firsts(of: items, name: \.name) == [.number: 1, .letter("A"): 2, .letter("B"): 4])
    }

    /// What a CarPlay list shows as sections: in index order, each keeping its items' order.
    @Test func itemsGroupInIndexOrderKeepingTheirOwn() {
        let groups = IndexSection.grouped(["Björk", "beck", "ABBA", "2Pac", "Кино", "Air"]) { $0 }
        #expect(groups.map(\.section) == [.number, .letter("A"), .letter("B"), .otherScript])
        #expect(groups.map(\.items) == [["2Pac"], ["ABBA", "Air"], ["Björk", "beck"], ["Кино"]])
    }

    @Test func theIndexRunsFromNumberThroughZToOtherScripts() {
        #expect(IndexSection.all.count == 28)
        #expect(IndexSection.all.first == .number && IndexSection.all.last == .otherScript)
    }
}
