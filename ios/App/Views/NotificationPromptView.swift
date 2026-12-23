import SwiftUI

/// Shown once after the first sign-in (design: notifications_permission_mobile), before the system's own prompt.
/// "Allow notifications" shows the system prompt; "Not now" closes this, and Profile can turn notifications on later.
struct NotificationPromptView: View {
    let onAllow: () -> Void
    let onNotNow: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: Theme.Spacing.gutterXl)
            VStack(spacing: Theme.Spacing.gutterMd) {
                Image(systemName: "bell.badge.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(Theme.gold)
                    .frame(width: 64, height: 64)
                    .background(Theme.surfaceContainerHigh, in: Circle())
                    .accessibilityHidden(true)
                Text("Stay in the loop")
                    .textStyle(Theme.Typography.headlineMd)
                    .foregroundStyle(Theme.onSurface)
                    .accessibilityAddTraits(.isHeader)
                Text("Get notified right away when a withdrawal request is sent, approved, or needs your decision.")
                    .textStyle(Theme.Typography.bodyLg)
                    .foregroundStyle(Theme.onSurfaceVariant)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, Theme.Spacing.gutterXl)
            Spacer(minLength: Theme.Spacing.gutterXl)
            VStack(spacing: Theme.Spacing.gutterMd) {
                Button("Allow notifications", action: onAllow).buttonStyle(PrimaryButtonStyle())
                Button("Not now", action: onNotNow).buttonStyle(SecondaryButtonStyle())
                Text("McDuck Bank")
                    .textStyle(Theme.Typography.labelSm)
                    .foregroundStyle(Theme.onSurfaceVariant)
                    .padding(.top, Theme.Spacing.gutterXs)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, Theme.Spacing.pageMargin)
            .padding(.bottom, Theme.Spacing.gutterLg)
        }
        .frame(maxWidth: 520, maxHeight: .infinity)
        .frame(maxWidth: .infinity)
        .background(Theme.surface)
        .preferredColorScheme(.dark)
    }
}

#if DEBUG
#Preview("Permission") { NotificationPromptView(onAllow: {}, onNotNow: {}) }
#endif
