// The app icons Appearance offers (plan D36). Plain Swift: `make icons` compiles this file with its generator, so the
// colors here are the only copy.

/// The drawing on an app icon: `Art/Icons/<rawValue>.svg`.
enum IconArt: String, CaseIterable, Sendable {
    case persian, bengal, siamese, sphynx, tuxedo, white, black
    case orangeTabby = "orange-tabby"
    case grayTabby = "gray-tabby"
    case rat

    /// The one the app ships with.
    static let standard = IconArt.persian
}

/// The background behind an icon's drawing: a gradient from top to bottom, as the default icon's.
enum IconBackground: String, CaseIterable, Sendable {
    case teal, navy, plum, coral, mustard, cream

    static let standard = IconBackground.teal

    /// sRGB, 0–1.
    typealias RGB = (red: Double, green: Double, blue: Double)

    /// Teal is `AppIcon.icon`'s fill, in light appearance.
    var gradient: (top: RGB, bottom: RGB) {
        switch self {
        case .teal: ((0.271, 0.655, 0.573), (0.184, 0.522, 0.455))
        case .navy: ((0.188, 0.302, 0.494), (0.114, 0.192, 0.341))
        case .plum: ((0.478, 0.247, 0.431), (0.345, 0.157, 0.310))
        case .coral: ((0.941, 0.553, 0.447), (0.851, 0.408, 0.306))
        case .mustard: ((0.910, 0.722, 0.306), (0.796, 0.584, 0.173))
        case .cream: ((0.965, 0.925, 0.851), (0.902, 0.839, 0.722))
        }
    }
}

/// An app icon: a drawing on a background.
struct IconChoice: Hashable, Sendable {
    var art: IconArt
    var background: IconBackground

    static let standard = IconChoice(art: .standard, background: .standard)

    /// The name of its alternate icon in the asset catalog (`make icons`); nil for the app's own icon.
    var alternateName: String? {
        self == .standard ? nil : "\(art.rawValue)-\(background.rawValue)"
    }

    /// Its drawing on 1024 points, as on the app's own icon (`AppIcon.icon`'s layer scale).
    static let artScale = 0.88
}
