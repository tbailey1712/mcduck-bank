import SwiftUI
import BankCore

/// One entry in a sheet (design: member_transactions_detail_mobile): type, big signed amount, then Date, Description,
/// Reason and Balance after. A reversed entry carries a "Reversed" tag and the reason it was reversed.
struct EntryDetailView: View {
    let detail: EntryDetail
    let onClose: () -> Void
    /// Managers only, and only for an entry that can still be reversed.
    var reverse: ReverseSupport?
    /// Called after the entry was reversed and the Reverse sheet closed.
    var onReversed: () -> Void = {}
    @State private var reversing: ReverseModel?
    /// The model of the Reverse sheet that was last opened, to see after it closes whether the entry was reversed.
    @State private var lastReversal: ReverseModel?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.gutterLg) {
                HStack(spacing: Theme.Spacing.gutterSm) {
                    Text(detail.title)
                        .textStyle(Theme.Typography.titleMd)
                        .foregroundStyle(detail.row.tone.color)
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
                    .foregroundStyle(detail.row.tone.color)
                    .strikethrough(detail.isReversed)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.3)
                    .accessibilityLabel((detail.isCredit ? "plus " : "minus ") + DisplayText.spoken(detail.row.amount)
                                        + (detail.isReversed ? ", reversed" : ""))
                VStack(spacing: 0) {
                    line("Date", detail.dateText)
                    if let text = detail.descriptionText { divider; line("Description", text) }
                    if let original = detail.originalCommentText { divider; line("Original comment", original) }
                    if detail.isReversed { divider; line("Status", "Reversed") }
                    if let reason = detail.reasonText { divider; line("Reason", reason) }
                    if let after = detail.balanceAfterText { divider; line("Balance after", after) }
                }
                .frame(maxWidth: .infinity)
                .background(Theme.surfaceContainerHigh, in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.lg))
                if let reverse {
                    Button(role: .destructive) { open(reverse) } label: { Text("Reverse") }
                        .buttonStyle(SecondaryButtonStyle(tint: Theme.softRed))
                        .accessibilityHint("Undoes this entry. You will be asked for a reason.")
                }
            }
            .padding(Theme.Spacing.gutterXl)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.surfaceContainer)
        .sheet(item: $reversing, onDismiss: {
            // After a success, or an unknown outcome (Done, or a swipe once it is over) the history reloads and this stale detail closes;
            // anything else leaves the entry as it was.
            let reversed = lastReversal?.mayHaveChangedTheLedger == true
            lastReversal = nil
            if reversed { reverse?.onReversed(); onReversed() }
        }) { model in
            ReverseView(model: model)
                .presentationDragIndicator(.visible)
                .presentationBackground(Theme.surfaceContainer)
                .presentationCornerRadius(Theme.Radius.xl)
        }
        #if DEBUG
        .onAppear {   // `-openReverseSheet` (screenshots only)
            if DebugLaunch.arguments.contains("-openReverseSheet"), let reverse {
                Task { try? await Task.sleep(nanoseconds: 500_000_000); if reversing == nil { open(reverse) } }
            }
        }
        #endif
    }

    private func open(_ support: ReverseSupport) {
        let model = support.makeModel(detail.row)
        lastReversal = model
        reversing = model
    }

    private var divider: some View { Divider().overlay(Theme.outlineVariant) }

    private func line(_ label: String, _ value: String) -> some View { LabelValueLine(label: label, value: value) }
}

/// One line of a details card: the label at the left and the value at the right, stacked at accessibility sizes.
struct LabelValueLine: View {
    let label: String
    let value: String
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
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
