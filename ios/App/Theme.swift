import SwiftUI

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

    // Spacing
    enum Spacing {
        static let xs: CGFloat = 4
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
        static let xl: CGFloat = 24
        static let section: CGFloat = 28
        static let pageMargin: CGFloat = 16
    }

    // Radii
    enum Radius {
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
        static let xl: CGFloat = 24
        static let full: CGFloat = 9999
    }

    // Type styles (system font standing in for Inter; size, weight; line height and tracking in comments)
    enum Typography {
        static let displayLg = Font.system(size: 44, weight: .bold)          // 50, -1
        static let displayLgMobile = Font.system(size: 32, weight: .bold)    // 38, -0.75
        static let headlineLg = Font.system(size: 34, weight: .bold)         // 40, -0.5
        static let headlineLgMobile = Font.system(size: 28, weight: .bold)   // 34, -0.4
        static let headlineMd = Font.system(size: 22, weight: .semibold)     // 28, -0.25
        static let titleMd = Font.system(size: 17, weight: .semibold)        // 22, -0.2
        static let bodyLg = Font.system(size: 17, weight: .regular)          // 24, -0.1
        static let bodyMd = Font.system(size: 15, weight: .regular)          // 21, 0
        static let labelLg = Font.system(size: 16, weight: .semibold)        // 20, 0
        static let labelMd = Font.system(size: 13, weight: .semibold)        // 18, 0
        static let labelSm = Font.system(size: 12, weight: .medium)          // 12 -> 16, 0.1
    }
}
