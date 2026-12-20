import SwiftUI
import BankCore

/// The pending rate change (design: manager_requests_mobile, second card). Four figures, each to two decimals.
struct RateChangeCard: View {
    let change: RateChange
    let model: RequestsModel
    let onApprove: () -> Void
    let onReject: () -> Void
    let onRelease: () -> Void

    var body: some View {
        let f = RequestsModel.figures(change)
        VStack(alignment: .leading, spacing: Theme.Spacing.gutterLg) {
            HStack(spacing: Theme.Spacing.gutterSm) {
                Image(systemName: "percent").foregroundStyle(Theme.gold).accessibilityHidden(true)
                Text("Rate change to approve").textStyle(Theme.Typography.titleMd).foregroundStyle(Theme.onSurface)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: Theme.Spacing.gutterSm)
                Text("Interest").textStyle(Theme.Typography.labelSm).foregroundStyle(Theme.onGoldContainer)
                    .padding(.horizontal, Theme.Spacing.gutterMd).padding(.vertical, Theme.Spacing.gutterXs)
                    .background(Theme.goldContainer, in: Capsule())
            }
            VStack(spacing: 0) {
                row("Fed rate", f.fedRate)
                Divider().overlay(Theme.outlineVariant)
                row("Fed funds premium", f.fedFundsPremium)
                Divider().overlay(Theme.outlineVariant)
                row("Current rate", f.currentRate)
                Divider().overlay(Theme.outlineVariant)
                row("Proposed rate", f.proposedRate, emphasised: true)
            }
            .background(Theme.surfaceContainerLow, in: RoundedRectangle(cornerRadius: Theme.Radius.md))
            .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.md))
            Text("\(RequestsModel.proposedText(createdAt: change.createdAt, now: Date())). \(RequestsModel.rateTakesEffectText)")
                .textStyle(Theme.Typography.labelSm).foregroundStyle(Theme.onSurfaceVariant)
                .fixedSize(horizontal: false, vertical: true)
            DecisionButtons(id: change.id, model: model,
                            approveLabel: "Approve the new rate of \(f.proposedRate) a year",
                            rejectLabel: "Reject the new rate of \(f.proposedRate) a year",
                            onApprove: onApprove, onReject: onReject, onTryAgain: { retry() }, onRelease: onRelease)
            DecisionMessage(id: change.id, model: model)
        }
        .padding(Theme.Spacing.gutterLg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surfaceContainer, in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.lg).stroke(Theme.outline, lineWidth: 1))
        .accessibilityElement(children: .contain)
    }

    private func row(_ title: String, _ value: String, emphasised: Bool = false) -> some View {
        HStack {
            Text(title)
                .textStyle(emphasised ? Theme.Typography.labelLg : Theme.Typography.bodyLg)
                .foregroundStyle(emphasised ? Theme.onSurface : Theme.onSurfaceVariant)
            Spacer(minLength: Theme.Spacing.gutterSm)
            Text(value)
                .textStyle(emphasised ? Theme.Typography.titleMd : Theme.Typography.bodyLg)
                .foregroundStyle(emphasised ? Theme.gold : Theme.onSurface)
                .monospacedDigit()
        }
        .padding(.horizontal, Theme.Spacing.gutterLg)
        .padding(.vertical, Theme.Spacing.gutterMd)
        .background(emphasised ? Theme.surfaceContainerHigh : Color.clear)
        .accessibilityElement(children: .combine)
    }

    private func retry() {
        let model = self.model, change = self.change
        Task {
            if model.lockedDecision(for: change.id) == .rejected { await model.rejectRate(change) } else { await model.approveRate(change) }
        }
    }
}
