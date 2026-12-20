import SwiftUI
import BankCore

/// One ledger entry: what it was, when, and the signed amount (credits green, debits plain).
/// `.recent` is Home's compact row; `.history` is the Transactions row (type, description, date; amount over balance after,
/// a reversed entry struck through with a "Reversed" tag).
struct LedgerRowView: View {
    enum Style { case recent, history }
    let row: LedgerRow
    var style: Style = .recent
    @Environment(\.dynamicTypeSize) private var typeSize

    private var title: String {
        let text = row.description.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { return text }
        switch row.type {
        case .deposit?: return "Deposit"
        case .interest?: return "Interest"
        case .withdrawal?: return "Withdrawal"
        case .reversal?: return "Reversal"
        case .serviceCharge?, .bankfee?: return "Fee"
        case nil: return row.rawType.capitalized
        }
    }

    private var subtitle: String {
        let date = DisplayText.shortDate(businessDate: row.businessDate) ?? row.businessDate
        return row.reversedBy == nil ? date : date + " · Reversed"
    }

    private var titleView: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.gutterXs) {
            Text(title)
                .textStyle(Theme.Typography.titleMd)
                .foregroundStyle(Theme.onSurface)
                .lineLimit(typeSize.isAccessibilitySize ? 4 : 2)
            Text(subtitle)
                .textStyle(Theme.Typography.labelSm)
                .foregroundStyle(Theme.onSurfaceVariant)
                .monospacedDigit()
        }
    }

    private var amountView: some View {
        MoneyText(row.amount, direction: row.direction)
            .textStyle(Theme.Typography.titleMd)
            .foregroundStyle(row.direction == .credit ? Theme.green : Theme.onSurface)
            .strikethrough(row.reversedBy != nil)
            .lineLimit(1)
            .minimumScaleFactor(0.5)
    }

    // MARK: History style

    private var struck: Bool { row.isReversed }

    private var historyText: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.gutterXs) {
            HStack(spacing: Theme.Spacing.gutterSm) {
                Text(row.displayTitle)
                    .textStyle(Theme.Typography.titleMd)
                    .foregroundStyle(struck ? Theme.onSurfaceVariant : Theme.onSurface)
                    .strikethrough(struck)
                    .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
                if struck { ReversedTag() }
            }
            if let text = row.historyDescription {
                Text(text)
                    .textStyle(Theme.Typography.bodyMd)
                    .foregroundStyle(Theme.onSurfaceVariant)
                    .strikethrough(struck)
                    .lineLimit(typeSize.isAccessibilitySize ? 6 : 2)
            }
            Text(row.dateText)
                .textStyle(Theme.Typography.labelSm)
                .foregroundStyle(Theme.onSurfaceVariant)
                .monospacedDigit()
        }
    }

    private var historyAmounts: some View {
        VStack(alignment: typeSize.isAccessibilitySize ? .leading : .trailing, spacing: Theme.Spacing.gutterXs) {
            Text(Money.formatSigned(row.amount, direction: row.direction))
                .textStyle(Theme.Typography.titleMd)
                .foregroundStyle(struck ? Theme.onSurfaceVariant : row.direction == .credit ? Theme.green : Theme.onSurface)
                .strikethrough(struck)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.5)
            if let after = row.balanceAfter {
                Text(Money.format(after))
                    .textStyle(Theme.Typography.labelSm)
                    .foregroundStyle(Theme.onSurfaceVariant)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
            }
        }
    }

    private var historyBody: some View {
        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: Theme.Spacing.gutterSm) { historyText; historyAmounts }
            } else {
                HStack(alignment: .top, spacing: Theme.Spacing.gutterMd) {
                    historyText
                    Spacer(minLength: Theme.Spacing.gutterSm)
                    historyAmounts.layoutPriority(1)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Theme.Spacing.gutterLg)
        .padding(.vertical, Theme.Spacing.gutterMd)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(row.spokenSummary)
    }

    var body: some View {
        if style == .history { historyBody } else { recentBody }
    }

    private var recentBody: some View {
        // At accessibility text sizes the amount goes under the title instead of squeezing it.
        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: Theme.Spacing.gutterSm) { titleView; amountView }
            } else {
                HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.gutterMd) {
                    titleView
                    Spacer(minLength: Theme.Spacing.gutterSm)
                    amountView
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Theme.Spacing.gutterLg)
        .padding(.vertical, Theme.Spacing.gutterMd)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title), \(subtitle), \((row.direction == .credit ? "plus " : "minus ") + DisplayText.spoken(row.amount))")
    }
}

/// The small "Reversed" pill beside a struck-through entry.
struct ReversedTag: View {
    var body: some View {
        Text("Reversed")
            .textStyle(Theme.Typography.labelSm)
            .foregroundStyle(Theme.onSurfaceVariant)
            .padding(.horizontal, Theme.Spacing.gutterSm)
            .padding(.vertical, Theme.Spacing.gutterXs)
            .background(Theme.surfaceContainerHigh, in: Capsule())
            .fixedSize()
            .accessibilityHidden(true)
    }
}
