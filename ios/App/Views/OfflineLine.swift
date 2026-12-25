import SwiftUI
import BankCore

/// The quiet line at the top of the signed-in app while the device is offline or the session is not yet verified. Symbol and
/// words together (never colour alone); both scale with the text size, and the words wrap at the largest sizes instead of being
/// cut. VoiceOver reads it as one static line. It has no button, so it never takes focus. The text comes from `OfflineNotice`,
/// which words it by state.
struct OfflineLine: View {
    let text: String

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.gutterSm) {
            Image(systemName: "wifi.slash")
                .font(.footnote.weight(.semibold))   // a text style, so the symbol grows with the words
                .accessibilityHidden(true)
            Text(text)
                .textStyle(Theme.Typography.labelMd)
                .fixedSize(horizontal: false, vertical: true)
        }
        .foregroundStyle(Theme.onSurface)
        .padding(.horizontal, Theme.Spacing.pageMargin)
        .padding(.vertical, Theme.Spacing.gutterSm)
        .frame(maxWidth: .infinity, alignment: .leading)
        // The background reaches up under the status bar; the words stay below it.
        .background(Theme.surfaceContainerHigh.ignoresSafeArea(edges: .top))
        .overlay(alignment: .bottom) { Rectangle().fill(Theme.outlineVariant).frame(height: 1) }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
        .accessibilityAddTraits(.isStaticText)
    }
}
