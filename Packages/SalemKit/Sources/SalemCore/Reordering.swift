extension Array where Element: Identifiable {
    /// Puts the elements with `ids` right before the one with `target`, in their order here: rows dragged onto another
    /// in a table. Nothing moves if `target` is among them or isn't here.
    public mutating func move(_ ids: some Collection<Element.ID>, before target: Element.ID) {
        let moving = Set(ids)
        guard !moving.contains(target), contains(where: { $0.id == target }) else { return }
        let moved = filter { moving.contains($0.id) }
        removeAll { moving.contains($0.id) }
        insert(contentsOf: moved, at: firstIndex { $0.id == target }!)
    }
}
