import SalemCore
import Testing

struct ReorderingTests {
    struct Item: Identifiable, Equatable {
        let id: String
    }

    private func items(_ ids: String) -> [Item] { ids.map { Item(id: String($0)) } }

    @Test func movesBeforeTheTargetKeepingTheirOrder() {
        var list = items("abcdef")
        list.move(["e", "b"], before: "d")
        #expect(list == items("acbedf"))
    }

    @Test func movesUpToTheFirst() {
        var list = items("abcd")
        list.move(["d"], before: "a")
        #expect(list == items("dabc"))
    }

    @Test func nothingMovesOntoItselfOrAMissingTarget() {
        var list = items("abcd")
        list.move(["b", "c"], before: "c")
        list.move(["a"], before: "z")
        #expect(list == items("abcd"))
    }
}
