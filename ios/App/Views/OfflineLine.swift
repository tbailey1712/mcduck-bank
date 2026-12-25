import SwiftUI
import BankCore

/// The quiet line at the top of the signed-in app while the device is offline or the session is not yet verified. Symbol and
/// words together (never colour alone); it wraps at the largest text sizes instead of cutting the words, and VoiceOver reads it as
/// one static line. It has no button, so it never takes focus.
struct OfflineLine: View {
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.gutterSm) {
            Image(systemName: "wifi.slash")
                .font(.system(size: 13, weight: .semibold))
                .accessibilityHidden(true)
            Text(OfflineNotice.text)
                .textStyle(Theme.Typography.labelMd)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(Theme.onSurface)
        .padding(.horizontal, Theme.Spacing.pageMargin)
        .padding(.vertical, Theme.Spacing.gutterSm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surfaceContainerHigh)
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.outlineVariant).frame(height: 1) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(OfflineNotice.text)
        .accessibilityAddTraits(.isStaticText)
    }
}
