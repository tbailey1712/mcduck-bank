import SwiftUI
import BankCore

extension Color {
    init(hex: UInt32) {
        self.init(
            .sRGB,
            red: Double((hex >> 16) & 0xFF) / 255,
            green: Double((hex >> 8) & 0xFF) / 255,
            blue: Double(hex & 0xFF) / 255,
            opacity: 1
        )
    }
}

/// Tokens of mcduck_bank_design_system.md.
enum Theme {
    // Colours
    static let gold = Color(hex: 0xF4C14D)
    static let onGold = Color(hex: 0x261A00)
    static let goldContainer = Color(hex: 0x402D00)
    static let onGoldContainer = Color(hex: 0xFFDF9F)
    static let green = Color(hex: 0x3FB984)
    static let onGreen = Color(hex: 0x002113)
    static let greenContainer = Color(hex: 0x003823)
    static let onGreenContainer = Color(hex: 0x83F9BF)
    static let softRed = Color(hex: 0xE56B6F)
    /// Used for nothing but the correction tone (a reversal, an undo, an edit).
    static let violet = Color(hex: 0xB79CFF)
    /// Used for nothing but the interest tone.
    static let aqua = Color(hex: 0x5CC8F0)
    static let onSoftRed = Color(hex: 0x410009)
    static let softRedContainer = Color(hex: 0x650817)
    static let onSoftRedContainer = Color(hex: 0xFFDAD9)
    static let primary = Color(hex: 0xF4C14D)
    static let onPrimary = Color(hex: 0x261A00)
    static let error = Color(hex: 0xE56B6F)
    static let onError = Color(hex: 0x410009)
    static let surface = Color(hex: 0x0C0C0E)
    static let surfaceContainerLow = Color(hex: 0x141416)
    static let surfaceContainer = Color(hex: 0x1C1C1E)
    static let surfaceContainerHigh = Color(hex: 0x262629)
    static let surfaceContainerHighest = Color(hex: 0x303034)
    static let onSurface = Color(hex: 0xF3F0F2)
    static let onSurfaceVariant = Color(hex: 0xACAAAD)
    static let outline = Color(hex: 0x474649)
    static let outlineVariant = Color(hex: 0x2C2C2E)

    // Spacing (design file: gutter-xs ... gutter-xl, section, page-margin)
    enum Spacing {
        static let gutterXs: CGFloat = 4
        static let gutterSm: CGFloat = 8
        static let gutterMd: CGFloat = 12
        static let gutterLg: CGFloat = 16
        static let gutterXl: CGFloat = 24
        static let section: CGFloat = 28
        static let pageMargin: CGFloat = 16
    }

    // Radii
    enum Radius {
        static let sm: CGFloat = 8
        static let `default`: CGFloat = 12
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
        static let xl: CGFloat = 24
        static let full: CGFloat = 9999
    }

    // Motion
    enum Motion {
        static let stateChange = Animation.easeOut(duration: 0.100)
        static let surfaceEnter = Animation.timingCurve(0.2, 0, 0, 1, duration: 0.250)
        static let surfaceExit = Animation.timingCurve(0.3, 0, 1, 1, duration: 0.150)
    }

    /// A type style: font plus the line height and letter spacing of the design file.
    struct TextStyle {
        let size: CGFloat
        let weight: Font.Weight
        let lineHeight: CGFloat
        let tracking: CGFloat
        /// The system text style whose Dynamic Type curve this style follows.
        var relativeTo: Font.TextStyle = .body
    }

    // System font stands in for Inter. Amounts, percentages and list dates should add `.monospacedDigit()`.
    enum Typography {
        static let displayLg = TextStyle(size: 44, weight: .bold, lineHeight: 50, tracking: -1, relativeTo: .largeTitle)
        static let displayLgMobile = TextStyle(size: 32, weight: .bold, lineHeight: 38, tracking: -0.75, relativeTo: .largeTitle)
        static let headlineLg = TextStyle(size: 34, weight: .bold, lineHeight: 40, tracking: -0.5, relativeTo: .largeTitle)
        static let headlineLgMobile = TextStyle(size: 28, weight: .bold, lineHeight: 34, tracking: -0.4, relativeTo: .title)
        static let headlineMd = TextStyle(size: 22, weight: .semibold, lineHeight: 28, tracking: -0.25, relativeTo: .title2)
        static let titleMd = TextStyle(size: 17, weight: .semibold, lineHeight: 22, tracking: -0.2, relativeTo: .headline)
        static let bodyLg = TextStyle(size: 17, weight: .regular, lineHeight: 24, tracking: -0.1, relativeTo: .body)
        static let bodyMd = TextStyle(size: 15, weight: .regular, lineHeight: 21, tracking: 0, relativeTo: .subheadline)
        static let labelLg = TextStyle(size: 16, weight: .semibold, lineHeight: 20, tracking: 0, relativeTo: .callout)
        static let labelMd = TextStyle(size: 13, weight: .semibold, lineHeight: 18, tracking: 0, relativeTo: .footnote)
        static let labelSm = TextStyle(size: 12, weight: .medium, lineHeight: 16, tracking: 0.1, relativeTo: .caption)
    }
}

/// Applies a type style at the person's Dynamic Type size: the design size at the default setting, scaled along the
/// style's system text-style curve (line height and spacing scale with it).
struct ScaledTextStyle: ViewModifier {
    let style: Theme.TextStyle
    @ScaledMetric private var size: CGFloat

    init(_ style: Theme.TextStyle) {
        self.style = style
        _size = ScaledMetric(wrappedValue: style.size, relativeTo: style.relativeTo)
    }

    func body(content: Content) -> some View {
        let factor = size / style.size
        content
            .font(.system(size: size, weight: style.weight))
            .tracking(style.tracking * factor)
            .lineSpacing(max(0, style.lineHeight * factor - size * 1.2))
    }
}

extension View {
    func textStyle(_ style: Theme.TextStyle) -> some View {
        modifier(ScaledTextStyle(style))
    }
}

extension EntryTone {
    /// The one colour of each tone, on every screen that lists entries.
    var color: Color {
        switch self {
        case .moneyIn: Theme.green
        case .moneyOut: Theme.softRed
        case .asked: Theme.gold
        case .correction: Theme.violet
        case .void: Theme.onSurfaceVariant
        case .interest: Theme.aqua
        case .plain: Theme.onSurface
        }
    }
}
