import SwiftUI
import BankCore

/// Stands in for a section whose screen is a later task: each later task replaces one use of this view.
struct PlaceholderSectionView: View {
    let section: AppSection
    /// Until the Settings screen exists, the only way for a manager to sign out is here.
    var onSignOut: (() -> Void)?

    var body: some View {
        VStack(spacing: Theme.Spacing.gutterLg) {
            Image(systemName: section.symbol)
                .font(.system(size: 28))
                .foregroundStyle(Theme.onSurfaceVariant)
                .accessibilityHidden(true)
            Text(section.title).textStyle(Theme.Typography.headlineMd).foregroundStyle(Theme.onSurface)
            Text("This screen is coming soon.").textStyle(Theme.Typography.bodyMd).foregroundStyle(Theme.onSurfaceVariant)
            if let onSignOut {
                Button("Sign out", action: onSignOut).buttonStyle(SecondaryButtonStyle()).frame(maxWidth: 240)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.surface)
    }
}

#if DEBUG
#Preview { PlaceholderSectionView(section: .transactions) }
#endif
