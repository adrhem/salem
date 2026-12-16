import Testing

@testable import SalemCore

struct InputSequenceTests {
    /// It ends wherever it starts, after a false start that overlaps it too, and then starts over.
    @Test func endsWhereverItStarts() {
        var sequence = InputSequence(["up", "up", "down", "down"])
        let ends = ["left", "up", "up", "up", "down", "down", "down", "up", "up", "down", "down"].map {
            sequence.take($0)
        }
        #expect(ends.indices.filter { ends[$0] } == [5, 10])
    }
}
