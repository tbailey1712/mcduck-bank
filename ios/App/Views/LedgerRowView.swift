import SwiftUI
import BankCore

/// One ledger entry: what it was, when, and the signed amount (credits green, debits plain).
struct LedgerRowView: View {
    let row: LedgerRow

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

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.gutterMd) {
            VStack(alignment: .leading, spacing: Theme.Spacing.gutterXs) {
                Text(title)
                    .textStyle(Theme.Typography.titleMd)
                    .foregroundStyle(Theme.onSurface)
                    .lineLimit(2)
                Text(subtitle)
                    .textStyle(Theme.Typography.labelSm)
                    .foregroundStyle(Theme.onSurfaceVariant)
                    .monospacedDigit()
            }
            Spacer(minLength: Theme.Spacing.gutterSm)
            MoneyText(row.amount, direction: row.direction)
                .textStyle(Theme.Typography.titleMd)
                .foregroundStyle(row.direction == .credit ? Theme.green : Theme.onSurface)
                .strikethrough(row.reversedBy != nil)
        }
        .padding(.horizontal, Theme.Spacing.gutterLg)
        .padding(.vertical, Theme.Spacing.gutterMd)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(title), \(subtitle), \((row.direction == .credit ? "plus " : "minus ") + DisplayText.spoken(row.amount))")
    }
}
