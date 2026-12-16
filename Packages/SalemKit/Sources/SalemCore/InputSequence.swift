/// Recognizes a fixed sequence of inputs (gestures, keys) as they come, one at a time, wherever it starts among them.
public struct InputSequence<Input: Equatable & Sendable>: Sendable {
    public let steps: [Input]
    /// The latest inputs, at most as many as `steps`.
    private var recent: [Input] = []

    public init(_ steps: [Input]) {
        self.steps = steps
    }

    /// Takes `input`; true when it ends the sequence, which then starts over. The latest inputs are compared, not a
    /// count of matches: "↑ ↑ ↑ ↓" still ends "↑ ↑ ↓".
    public mutating func take(_ input: Input) -> Bool {
        recent.append(input)
        if recent.count > steps.count { recent.removeFirst() }
        guard recent == steps else { return false }
        recent = []
        return true
    }
}
