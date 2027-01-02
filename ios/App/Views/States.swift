import SwiftUI
import BankCore

// Shared renderings of the four states of every `Loadable`: loading (skeleton shapes), content, empty,
// and error with Retry. An error never shows an amount.

/// A grey placeholder bar. `onCard` picks the shade that reads against a card rather than the page.
struct SkeletonBar: View {
    var width: CGFloat?
    var height: CGFloat = 16
    var onCard = true

    var body: some View {
        RoundedRectangle(cornerRadius: Theme.Radius.sm)
            .fill(onCard ? Theme.surfaceContainerHigh : Theme.surfaceContainer)
            .frame(width: width, height: height)
            .accessibilityHidden(true)
    }
}

/// A rounded card on the grouped surface.
struct CardBackground: ViewModifier {
    func body(content: Content) -> some View {
        content.background(Theme.surfaceContainer, in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
    }
}
extension View {
    func card() -> some View { modifier(CardBackground()) }
}

/// Skeleton rows inside a card (design: member_home_loading).
struct SkeletonRows: View {
    var rows = 3
    private let widths: [CGFloat] = [96, 112, 80]

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.gutterMd) {
            ForEach(0..<rows, id: \.self) { i in
                HStack {
                    SkeletonBar(width: widths[i % widths.count], height: 20)
                    Spacer()
                    SkeletonBar(width: 64, height: 20)
                }
            }
        }
        .padding(Theme.Spacing.gutterLg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading")
    }
}

struct EmptyStateView: View {
    var symbol: String?
    /// A picture, 160 points wide, in place of the symbol.
    var picture: String?
    let title: String
    let message: String
    var tint: Color = Theme.onSurfaceVariant

    var body: some View {
        VStack(spacing: Theme.Spacing.gutterSm) {
            if let picture {
                Image(picture)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 160)
                    .accessibilityHidden(true)
            } else if let symbol {
                Image(systemName: symbol)
                    .font(.system(size: 24))
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)
            }
            Text(title)
                .textStyle(Theme.Typography.titleMd)
                .foregroundStyle(Theme.onSurface)
                .multilineTextAlignment(.center)
            Text(message)
                .textStyle(Theme.Typography.bodyMd)
                .foregroundStyle(Theme.onSurfaceVariant)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(Theme.Spacing.gutterXl)
        .card()
        .accessibilityElement(children: .combine)
    }
}

struct ErrorStateView: View {
    let title: String
    let message: String
    let retry: () -> Void

    /// The sentence under an error title: offline gets the design's wording, anything else the server's own message.
    static func message(for error: BankError, offlineSuffix: String = "") -> String {
        if error == .offline { return "Check your connection and try again." + offlineSuffix }
        return error.message
    }

    var body: some View {
        VStack(spacing: Theme.Spacing.gutterMd) {
            Image(systemName: "icloud.slash")
                .font(.system(size: 20))
                .foregroundStyle(Theme.softRed)
                .frame(width: 48, height: 48)
                .background(Theme.softRedContainer, in: Circle())
                .accessibilityHidden(true)
            VStack(spacing: Theme.Spacing.gutterXs) {
                Text(title)
                    .textStyle(Theme.Typography.titleMd)
                    .foregroundStyle(Theme.onSurface)
                Text(message)
                    .textStyle(Theme.Typography.bodyMd)
                    .foregroundStyle(Theme.onSurfaceVariant)
                    .multilineTextAlignment(.center)
            }
            .accessibilityElement(children: .combine)
            Button(action: retry) {
                Label("Retry", systemImage: "arrow.clockwise")
            }
            .buttonStyle(RetryButtonStyle())
        }
        .frame(maxWidth: .infinity)
        .padding(Theme.Spacing.gutterXl)
        .card()
    }
}

private struct RetryButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .textStyle(Theme.Typography.labelLg)
            .foregroundStyle(Theme.onSurface)
            .tint(Theme.gold)
            .padding(.horizontal, Theme.Spacing.gutterXl)
            .padding(.vertical, Theme.Spacing.gutterMd)
            .frame(minHeight: 44)
            .background(configuration.isPressed ? Theme.surfaceContainerHighest : Theme.surfaceContainerHigh,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.default))
    }
}

/// One of loading, content, empty or error-with-Retry for a `Loadable`.
struct LoadableContent<Value, Loading: View, Empty: View, Content: View>: View {
    let state: Loadable<Value>
    var isEmpty: (Value) -> Bool = { _ in false }
    let errorTitle: String
    var errorSuffix = ""
    let retry: () -> Void
    @ViewBuilder let loading: () -> Loading
    @ViewBuilder let empty: () -> Empty
    @ViewBuilder let content: (Value) -> Content

    var body: some View {
        switch state {
        case .loading:
            loading()
        case .loaded(let value):
            if isEmpty(value) { empty() } else { content(value) }
        case .failed(let error):
            ErrorStateView(title: errorTitle, message: ErrorStateView.message(for: error, offlineSuffix: errorSuffix), retry: retry)
        }
    }
}

/// Amount text: tabular digits and a spoken label.
struct MoneyText: View {
    let text: String
    let spoken: String

    init(_ cents: Cents) { text = Money.format(cents); spoken = DisplayText.spoken(cents) }
    init(_ cents: Cents, direction: Direction) {
        text = Money.formatSigned(cents, direction: direction)
        spoken = (direction == .credit ? "plus " : "minus ") + DisplayText.spoken(cents)
    }
    init(text: String, spoken: String) { self.text = text; self.spoken = spoken }

    var body: some View {
        Text(text)
            .monospacedDigit()
            .accessibilityLabel(spoken)
    }
}

extension AppSection {
    var symbol: String {
        switch self {
        case .home: "house.fill"
        case .transactions: "list.bullet.rectangle.portrait"
        case .profile: "person.fill"
        case .requests: "tray.full.fill"
        case .customers: "person.2.fill"
        case .activity: "clock.arrow.circlepath"
        case .settings: "gearshape.fill"
        }
    }
}
