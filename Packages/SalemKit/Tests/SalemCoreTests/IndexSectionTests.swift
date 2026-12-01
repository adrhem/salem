import Testing

@testable import SalemCore

struct IndexSectionTests {
    @Test func namesGoUnderTheirFirstLetterWithoutAccentOrCase() {
        #expect(IndexSection("abba") == .letter("A"))
        #expect(IndexSection("  Éxitos") == .letter("E"))
        #expect(IndexSection("ñu") == .letter("N"))
    }

    @Test func digitsAndSymbolsGoUnderNumberAndOtherScriptsLast() {
        for name in ["2Pac", "(What's the Story)", "", "Ørkenen"] { #expect(IndexSection(name) == .number) }
        for name in ["Кино", "ゆらゆら帝国", "坂本龍一", "Ελλάδα"] { #expect(IndexSection(name) == .otherScript) }
    }

    @Test func theIndexRunsFromNumberThroughZToOtherScripts() {
        #expect(IndexSection.all.count == 28)
        #expect(IndexSection.all.first == .number && IndexSection.all.last == .otherScript)
    }
}
