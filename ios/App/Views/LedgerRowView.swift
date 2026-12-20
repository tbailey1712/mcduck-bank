import SwiftUI
import BankCore

/// One ledger entry: what it was, when, and the signed amount (credits green, debits plain).
struct LedgerRowView: View {
    let row: LedgerRow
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

    var body: some View {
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
