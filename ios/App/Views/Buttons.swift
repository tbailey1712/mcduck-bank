import SwiftUI

/// Gold primary action (design: button-primary). Dimmed when disabled.
struct PrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .textStyle(Theme.Typography.labelLg)
            .foregroundStyle(Theme.onGold)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, Theme.Spacing.gutterXl)
            .padding(.vertical, Theme.Spacing.gutterMd)
            .frame(minHeight: 44)
            .background(Theme.gold.opacity(isEnabled ? 1 : 0.4), in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
            .opacity(configuration.isPressed ? 0.85 : 1)
            .scaleEffect(configuration.isPressed ? 0.97 : 1)
            .animation(Theme.Motion.stateChange, value: configuration.isPressed)
    }
}

/// Grey secondary action (design: button-secondary).
struct SecondaryButtonStyle: ButtonStyle {
    var tint: Color = Theme.onSurface
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .textStyle(Theme.Typography.labelLg)
            .foregroundStyle(tint)
            .frame(maxWidth: .infinity)
            .padding(.horizontal, Theme.Spacing.gutterXl)
            .padding(.vertical, Theme.Spacing.gutterMd)
            .frame(minHeight: 44)
            .background(isEnabled ? (configuration.isPressed ? Theme.surfaceContainerHighest : Theme.surfaceContainerHigh) : Color.clear,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
            // Disabled must look disabled on a grey card too: the grey fill goes, a thin dashed outline stays, the label fades.
            .overlay {
                if !isEnabled {
                    RoundedRectangle(cornerRadius: Theme.Radius.lg)
                        .strokeBorder(Theme.outlineVariant, style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                }
            }
            .opacity(isEnabled ? 1 : 0.5)
            .animation(Theme.Motion.stateChange, value: configuration.isPressed)
    }
}
