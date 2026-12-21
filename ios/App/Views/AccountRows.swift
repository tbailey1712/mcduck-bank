import SwiftUI
import BankCore

// Small account rows shared by Profile (member) and Settings (manager): the header card, one label/value row,
// the rate, notifications and version rows, and Sign out. Each row is one accessibility element (label then value).

/// A card holding rows with a hairline between them: the rows sit one point apart on a hairline-coloured ground, and each
/// row paints the card colour (see `InfoRow`), so only supported SwiftUI is used.
struct RowGroup<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(spacing: 1) { content }
            .background(Theme.outlineVariant)
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.lg))
    }
}

/// Avatar, name and email (design: member_profile_mobile, top card).
struct AccountHeaderCard: View {
    let name: String
    let email: String
    var photoURL: URL?

    var body: some View {
        HStack(spacing: Theme.Spacing.gutterLg) {
            avatar
            VStack(alignment: .leading, spacing: Theme.Spacing.gutterXs) {
                Text(name).textStyle(Theme.Typography.titleMd).foregroundStyle(Theme.onSurface)
                Text(email).textStyle(Theme.Typography.bodyMd).foregroundStyle(Theme.onSurfaceVariant)
                    .lineLimit(1).minimumScaleFactor(0.5)
            }
            Spacer(minLength: 0)
        }
        .padding(Theme.Spacing.gutterLg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
        .accessibilityElement(children: .combine)
    }

    private var avatar: some View {
        Group {
            if let photoURL {
                AsyncImage(url: photoURL) { phase in
                    if let image = phase.image { image.resizable().scaledToFill() } else { initials }
                }
            } else {
                initials
            }
        }
        .frame(width: 48, height: 48)
        .clipShape(Circle())
        .accessibilityHidden(true)
    }

    private var initials: some View {
        Text(DisplayText.initials(name))
            .textStyle(Theme.Typography.titleMd)
            .foregroundStyle(Theme.onGold)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Theme.gold)
    }
}

/// A label on the left and a value (any view) on the right; stacked at accessibility text sizes.
struct InfoRow<Value: View>: View {
    let label: String
    @ViewBuilder let value: Value
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Spacing.gutterXs))
                                                  : AnyLayout(HStackLayout(spacing: Theme.Spacing.gutterMd))
        layout {
            Text(label).textStyle(Theme.Typography.bodyLg).foregroundStyle(Theme.onSurface)
            if !typeSize.isAccessibilitySize { Spacer(minLength: Theme.Spacing.gutterSm) }
            value
        }
        .padding(.horizontal, Theme.Spacing.gutterLg)
        .padding(.vertical, Theme.Spacing.gutterMd)
        .frame(minHeight: 52)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surfaceContainer)
    }
}

/// The muted text a row shows on its right.
struct RowValueText: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View {
        Text(text).textStyle(Theme.Typography.bodyMd).foregroundStyle(Theme.onSurfaceVariant).monospacedDigit()
            .multilineTextAlignment(.trailing)
    }
}

/// "Interest rate" with its own loading and error state: a failed bank read affects only this row.
struct RateRow: View {
    let state: Loadable<Bank>
    let rateText: String?
    let retry: () -> Void

    var body: some View {
        switch state {
        case .loading:
            InfoRow(label: "Interest rate") { SkeletonBar(width: 150, height: 16) }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Interest rate, loading")
        case .loaded:
            InfoRow(label: "Interest rate") { RowValueText(rateText ?? "") }
                .accessibilityElement(children: .combine)
        case .failed(let error):
            InfoRow(label: "Interest rate") {
                HStack(spacing: Theme.Spacing.gutterSm) {
                    Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Theme.softRed).accessibilityHidden(true)
                    Text(error == .offline ? "Offline" : "Couldn't load")
                        .textStyle(Theme.Typography.bodyMd).foregroundStyle(Theme.onSurfaceVariant)
                    Button("Retry", action: retry)
                        .textStyle(Theme.Typography.labelLg).foregroundStyle(Theme.gold)
                        .buttonStyle(.plain).frame(minHeight: 44)
                }
            }
            .accessibilityElement(children: .contain)
        }
    }
}

/// "Notifications": On, Not set up with a "Turn on" button, or Off in Settings with an "Open Settings" button.
struct NotificationsRow: View {
    let text: String
    var action: NotificationAction?
    var onAction: () -> Void = {}

    var body: some View {
        InfoRow(label: "Notifications") {
            HStack(spacing: Theme.Spacing.gutterSm) {
                RowValueText(text).accessibilityLabel("Notifications, \(text)")
                if let action {
                    Button(action.title, action: onAction)
                        .textStyle(Theme.Typography.labelLg).foregroundStyle(Theme.gold)
                        .buttonStyle(.plain).frame(minHeight: 44)
                        .accessibilityHint(action.hint ?? "")
                }
            }
        }
        .accessibilityElement(children: .contain)
    }
}

struct VersionRow: View {
    let text: String
    var body: some View {
        InfoRow(label: "App version") { RowValueText(text) }.accessibilityElement(children: .combine)
    }
}

/// Shown only for builds that are not production, so a tester can tell builds apart.
struct EnvironmentRow: View {
    let name: String
    var body: some View {
        InfoRow(label: "Environment") { RowValueText(name) }.accessibilityElement(children: .combine)
    }
}

/// Sign out, with a confirmation, progress while it runs, and no second tap while it does.
struct SignOutButton: View {
    let isRunning: Bool
    let action: () -> Void
    @State private var confirming = false

    var body: some View {
        Button(role: .destructive) { confirming = true } label: {
            if isRunning {
                HStack(spacing: Theme.Spacing.gutterSm) {
                    ProgressView().controlSize(.small)
                    Text("Signing out")
                }
            } else {
                Text("Sign out")
            }
        }
        .buttonStyle(SecondaryButtonStyle(tint: Theme.softRed))
        .disabled(isRunning)
        .accessibilityLabel(isRunning ? "Signing out" : "Sign out")
        .confirmationDialog("Sign out of McDuck Bank?", isPresented: $confirming, titleVisibility: .visible) {
            Button("Sign out", role: .destructive, action: action)
            Button("Cancel", role: .cancel) {}
        }
    }
}
