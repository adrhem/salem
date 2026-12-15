import SalemCore
import SwiftUI

/// Settings › Appearance (plan D36): the accent color, and the app icon. The Mac's Settings has the same in a tab.
struct AppearanceSettings: View {
    @AppStorage(Accent.key) private var accent = Accent.red

    var body: some View {
        Form {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Accent Color")
                    AccentPicker(accent: $accent)
                }
            }
            AppIconSection()
        }
        .navigationTitle("Appearance")
    }
}

/// The app icon: a drawing on a background, picked apart. The iPhone's and iPad's Home Screen change, which the system
/// confirms in an alert; the Mac's Dock changes while Salem runs.
struct AppIconSection: View {
    @AppStorage(IconChoice.artKey) private var art = IconArt.standard
    @AppStorage(IconChoice.backgroundKey) private var background = IconBackground.standard
    @AppStorage(IconChoice.allArtKey) private var allArt = false
    @State private var touches = InputSequence<PreviewInput>(
        [.up, .up, .down, .down, .left, .right, .left, .right, .hold, .tap])
    @State private var keys = InputSequence<PreviewInput>(
        [.up, .up, .down, .down, .left, .right, .left, .right, .b, .a])
    @FocusState private var focused: Bool

    private var choice: IconChoice { IconChoice(art: art, background: background) }

    var body: some View {
        Section("App Icon") {
            IconPreview(choice: choice, side: 120)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 8)
                .contentShape(Rectangle())
                // Over the form's scrolling: a vertical swipe here is the preview's.
                .highPriorityGesture(DragGesture(minimumDistance: 20).onEnded { take(.swipe($0.translation)) })
                .onTapGesture { take(.tap) }
                .onLongPressGesture(minimumDuration: 0.5) { take(.hold) }
                .focusable()
                .focusEffectDisabled()
                .focused($focused)
                .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow, "a", "b"]) { press in
                    guard let input = PreviewInput.key(press) else { return .ignored }
                    take(input)
                    return .handled
                }
                .onAppear { focused = true }
                .accessibilityHidden(true)  // the pickers below say what it shows
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 56), spacing: 12)], spacing: 12) {
                ForEach(IconArt.allCases.filter { $0 != .rat || allArt }, id: \.self) { option in
                    Button {
                        art = option
                    } label: {
                        IconPreview(choice: IconChoice(art: option, background: background), side: 56)
                            .padding(3)
                            .overlay {
                                if option == art {
                                    RoundedRectangle(cornerRadius: 62 * IconPreview.cornerRatio, style: .continuous)
                                        .strokeBorder(.tint, lineWidth: 2)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(option.title))
                    .accessibilityAddTraits(option == art ? .isSelected : [])
                    .transition(.scale.combined(with: .opacity))
                }
            }
            .padding(.vertical, 4)
            HStack {
                ForEach(IconBackground.allCases, id: \.self) { option in
                    Button {
                        background = option
                    } label: {
                        Circle()
                            .fill(option.fill)
                            .frame(width: 28, height: 28)
                            .overlay {
                                if option == background {
                                    Image(systemName: "checkmark").font(.caption.bold())
                                        .foregroundStyle(option == .cream ? .black : .white)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text(option.title))
                    .accessibilityAddTraits(option == background ? .isSelected : [])
                    if option != IconBackground.allCases.last { Spacer(minLength: 0) }
                }
            }
            .padding(.vertical, 4)
        }
        .sensoryFeedback(.success, trigger: allArt)
        .onChange(of: choice) { AppDelegate.shared.showIcon() }
    }

    private func take(_ input: PreviewInput?) {
        guard let input else { return }
        // Both, each time: the swipes start either one.
        let touched = touches.take(input)
        let typed = keys.take(input)
        if touched || typed, !allArt { withAnimation { allArt = true } }
    }
}

/// What the preview takes: swipes, a hold and a tap, or keys.
enum PreviewInput: Equatable, Sendable {
    case up, down, left, right, hold, tap, a, b

    /// A swipe by `translation`, along its longer side.
    static func swipe(_ translation: CGSize) -> Self {
        if abs(translation.width) > abs(translation.height) {
            translation.width < 0 ? .left : .right
        } else {
            translation.height < 0 ? .up : .down
        }
    }

    static func key(_ press: KeyPress) -> Self? {
        switch press.key {
        case .upArrow: .up
        case .downArrow: .down
        case .leftArrow: .left
        case .rightArrow: .right
        default:
            switch press.characters.lowercased() {
            case "a": .a
            case "b": .b
            default: nil
            }
        }
    }
}

/// An app icon as the Home Screen shows it: the drawing on its background, in a rounded square.
struct IconPreview: View {
    let choice: IconChoice
    let side: CGFloat

    /// The corner radius of an icon `side` wide, as a ratio of its side.
    static let cornerRatio = 0.2237

    var body: some View {
        Rectangle()
            .fill(choice.background.fill)
            .overlay {
                Image("IconArt/\(choice.art.rawValue)")
                    .resizable()
                    .scaledToFit()
                    .padding(side * (1 - IconChoice.artScale) / 2)
            }
            .frame(width: side, height: side)
            .clipShape(RoundedRectangle(cornerRadius: side * Self.cornerRatio, style: .continuous))
    }
}

extension IconChoice {
    static let artKey = "appearance.iconArt"
    static let backgroundKey = "appearance.iconBackground"
    /// Whether every drawing is offered.
    static let allArtKey = "appearance.allIconArt"

    /// The icon picked in Appearance (plan D15: this device's).
    static var current: IconChoice {
        let defaults = UserDefaults.salem
        return IconChoice(
            art: defaults.string(forKey: artKey).flatMap(IconArt.init) ?? .standard,
            background: defaults.string(forKey: backgroundKey).flatMap(IconBackground.init) ?? .standard)
    }
}

extension IconArt {
    var title: LocalizedStringResource {
        switch self {
        case .persian: "Persian"
        case .bengal: "Bengal"
        case .siamese: "Siamese"
        case .sphynx: "Sphynx"
        case .tuxedo: "Tuxedo"
        case .white: "White"
        case .black: "Black"
        case .orangeTabby: "Orange Tabby"
        case .grayTabby: "Gray Tabby"
        case .rat: "Rat"
        }
    }
}

extension IconBackground {
    var title: LocalizedStringResource {
        switch self {
        case .teal: "Teal"
        case .navy: "Navy"
        case .plum: "Plum"
        case .coral: "Coral"
        case .mustard: "Mustard"
        case .cream: "Cream"
        }
    }

    /// Its gradient, top to bottom.
    var fill: LinearGradient {
        let (top, bottom) = gradient
        return LinearGradient(
            colors: [top, bottom].map { Color(.sRGB, red: $0.red, green: $0.green, blue: $0.blue) },
            startPoint: .top, endPoint: .bottom)
    }
}
