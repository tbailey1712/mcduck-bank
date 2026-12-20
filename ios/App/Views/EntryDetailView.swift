import SwiftUI
import BankCore

/// One entry in a sheet (design: member_transactions_detail_mobile): type, big signed amount, then Date, Description,
/// Reason and Balance after. A reversed entry carries a "Reversed" tag and the reason it was reversed.
struct EntryDetailView: View {
    let detail: EntryDetail
    let onClose: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    private var amountColor: Color {
        detail.isReversed ? Theme.onSurfaceVariant : detail.isCredit ? Theme.green : Theme.onSurface
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.gutterLg) {
                HStack(spacing: Theme.Spacing.gutterSm) {
                    Text(detail.title)
                        .textStyle(Theme.Typography.titleMd)
                        .foregroundStyle(Theme.onSurface)
                        .accessibilityAddTraits(.isHeader)
                    if detail.isReversed { ReversedTag() }
                    Spacer(minLength: Theme.Spacing.gutterSm)
                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Theme.onSurface)
                            .frame(width: 44, height: 44)
                            .background(Theme.surfaceContainerHigh, in: Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close details")
                }
                Text(detail.amountText)
                    .textStyle(Theme.Typography.displayLgMobile)
                    .foregroundStyle(amountColor)
                    .strikethrough(detail.isReversed)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.3)
                    .accessibilityLabel((detail.isCredit ? "plus " : "minus ") + DisplayText.spoken(detail.row.amount)
                                        + (detail.isReversed ? ", reversed" : ""))
                VStack(spacing: 0) {
                    line("Date", detail.dateText)
                    if let text = detail.descriptionText { divider; line("Description", text) }
                    if detail.isReversed { divider; line("Status", "Reversed") }
                    if let reason = detail.reasonText { divider; line("Reason", reason) }
                    if let after = detail.balanceAfterText { divider; line("Balance after", after) }
                }
                .frame(maxWidth: .infinity)
                .background(Theme.surfaceContainerHigh, in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.lg))
            }
            .padding(Theme.Spacing.gutterXl)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.surfaceContainer)
    }

    private var divider: some View { Divider().overlay(Theme.outlineVariant) }

    private func line(_ label: String, _ value: String) -> some View {
        let layout = typeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Spacing.gutterXs))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: Theme.Spacing.gutterMd))
        return layout {
            Text(label).textStyle(Theme.Typography.bodyMd).foregroundStyle(Theme.onSurfaceVariant)
            if !typeSize.isAccessibilitySize { Spacer(minLength: Theme.Spacing.gutterSm) }
            Text(value)
                .textStyle(Theme.Typography.bodyMd)
                .foregroundStyle(Theme.onSurface)
                .monospacedDigit()
                .multilineTextAlignment(typeSize.isAccessibilitySize ? .leading : .trailing)
        }
        .padding(.horizontal, Theme.Spacing.gutterLg)
        .padding(.vertical, Theme.Spacing.gutterMd)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
