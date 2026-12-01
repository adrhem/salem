import SalemCore
import SwiftUI

/// The A–Z strip on a shelf's right edge (`IndexSection`: "#", A–Z, then other scripts). Dragging along it magnifies
/// the letter under the finger, and a little its neighbors; letting go scrolls to that letter, or to the nearest one
/// with something under it. Letters with nothing are dimmed. With VoiceOver, swipe up or down to move between letters.
struct LetterIndex: View {
    /// In the order the shelf shows them.
    let sections: [IndexSection]
    let present: Set<IndexSection>
    let jump: (IndexSection) -> Void

    /// Below this many albums or folders, a shelf has no index: they fit in a screen or two.
    static let minimumItems = 30
    /// The row under the finger while dragging.
    @State private var touched: Int?
    /// Where VoiceOver's swipes left the index.
    @State private var adjusted: IndexSection?

    private let rowHeight: CGFloat = 16
    private let padding: CGFloat = 6

    var body: some View {
        VStack(spacing: 0) {
            ForEach(sections.indices, id: \.self) { row in
                label(sections[row])
                    .font(.system(size: 11, weight: .semibold))
                    .frame(width: 22, height: rowHeight)
                    .foregroundStyle(present.contains(sections[row]) ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                    .background {
                        // Readable over the covers: the letter under the finger on a disc.
                        if row == touched { Circle().fill(.regularMaterial).frame(width: 18, height: 18) }
                    }
                    .scaleEffect(scale(row), anchor: .trailing)
                    .offset(x: -(scale(row) - 1) * 16)  // the magnified letters bulge out to the left
            }
        }
        .padding(.vertical, padding)
        .background {
            if touched != nil { Capsule().fill(.regularMaterial) }
        }
        .contentShape(.rect)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { drag in
                    let row = Int((drag.location.y - padding) / rowHeight)
                    touched = min(max(row, 0), sections.count - 1)
                }
                .onEnded { _ in
                    if let touched, let target = nearestPresent(to: touched) { jump(target) }
                    touched = nil
                }
        )
        .sensoryFeedback(.selection, trigger: touched)
        .animation(.spring(duration: 0.2), value: touched)
        .accessibilityElement()
        .accessibilityLabel("Index")
        .accessibilityValue(adjusted.map(Self.spoken) ?? "")
        .accessibilityAdjustableAction { direction in
            let present = sections.filter(present.contains)
            let at = adjusted.flatMap(present.firstIndex) ?? -1
            let next = direction == .increment ? at + 1 : at - 1
            guard present.indices.contains(next) else { return }
            adjusted = present[next]
            jump(present[next])
        }
    }

    @ViewBuilder private func label(_ section: IndexSection) -> some View {
        switch section {
        case .number: Text("#")
        case .letter(let letter): Text(String(letter))
        case .otherScript: Image(systemName: "globe")
        }
    }

    private static func spoken(_ section: IndexSection) -> String {
        switch section {
        case .number: "Numbers and symbols"
        case .letter(let letter): String(letter)
        case .otherScript: "Other scripts"
        }
    }

    /// 2.4× under the finger, less for the two rows on each side.
    private func scale(_ row: Int) -> CGFloat {
        guard let touched else { return 1 }
        return switch abs(row - touched) {
        case 0: 2.4
        case 1: 1.7
        case 2: 1.25
        default: 1
        }
    }

    /// The section at `row` if it has something, else the next one down that has, else the closest one up.
    private func nearestPresent(to row: Int) -> IndexSection? {
        sections[row...].first(where: present.contains) ?? sections[..<row].last(where: present.contains)
    }
}

extension IndexSection {
    /// The first of `items` in each section, `name` giving each item's: where the index jumps to. `items` come sorted
    /// by that name.
    static func firsts<Item: Identifiable>(of items: [Item], name: (Item) -> String) -> [IndexSection: Item.ID] {
        var firsts: [IndexSection: Item.ID] = [:]
        for item in items where firsts[IndexSection(name(item))] == nil {
            firsts[IndexSection(name(item))] = item.id
        }
        return firsts
    }
}
