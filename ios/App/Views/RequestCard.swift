import SwiftUI
import BankCore

/// Reject and Approve for one item, shared by the withdrawal and rate change cards. Both buttons are disabled while a
/// call is out; the one being sent shows progress. After an unknown outcome the same button reads "Try again" and the other
/// stays disabled. After an accepted decision the buttons give way to "Approved" / "Rejected" until the item leaves.
struct DecisionButtons: View {
    let id: String
    let model: RequestsModel
    let approveLabel: String
    let rejectLabel: String
    let onApprove: () -> Void
    let onReject: () -> Void
    /// Resends the kept decision (same key) without asking again.
    let onTryAgain: () -> Void
    /// Asks to give up the kept decision ("Decide differently"); the view confirms first.
    let onRelease: () -> Void

    private var locked: RequestsModel.Decision? { model.lockedDecision(for: id) }
    private var canTryAgain: Bool {
        guard let e = model.errors[id] else { return false }
        return (e.isRetryable || e == .offline) && locked != nil && !model.isWorking(id)
    }

    var body: some View {
        if let decision = model.decision(for: id) {
            HStack(spacing: Theme.Spacing.gutterSm) {
                Image(systemName: decision == .approved ? "checkmark.circle.fill" : "xmark.circle.fill").accessibilityHidden(true)
                Text(decision.text)
            }
            .textStyle(Theme.Typography.labelLg)
            .foregroundStyle(decision == .approved ? Theme.onGreenContainer : Theme.onSurfaceVariant)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(decision == .approved ? Theme.greenContainer : Theme.surfaceContainerHigh,
                        in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
            .accessibilityElement(children: .combine)
        } else if model.isStale(id) {
            EmptyView()
        } else {
            let working = model.isWorking(id)
            VStack(spacing: Theme.Spacing.gutterSm) {
            HStack(spacing: Theme.Spacing.gutterMd) {
                Button(action: canTryAgain && locked == .rejected ? onTryAgain : onReject) {
                    label(canTryAgain && locked == .rejected ? "Try again" : "Reject", progress: working && locked == .rejected)
                }
                .buttonStyle(SecondaryButtonStyle())
                .disabled(!model.canReject(id))
                .opacity(model.canReject(id) ? 1 : 0.4)
                .accessibilityLabel(canTryAgain && locked == .rejected ? "Try again: \(rejectLabel)" : rejectLabel)
                Button(action: canTryAgain && locked == .approved ? onTryAgain : onApprove) {
                    label(canTryAgain && locked == .approved ? "Try again" : "Approve", progress: working && locked == .approved)
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(!model.canApprove(id))
                .accessibilityLabel(canTryAgain && locked == .approved ? "Try again: \(approveLabel)" : approveLabel)
            }
            if model.canRelease(id) {
                Button("Decide differently", action: onRelease)
                    .buttonStyle(.plain)
                    .textStyle(Theme.Typography.labelMd)
                    .foregroundStyle(Theme.gold)
                    .frame(minHeight: 44)
                    .accessibilityHint("Gives up the earlier decision so you can choose again")
            }
            }
        }
    }

    @ViewBuilder private func label(_ text: String, progress: Bool) -> some View {
        if progress { ProgressView().controlSize(.small).frame(minHeight: 20) } else { Text(text) }
    }
}

/// The server's message for an item, beside its card. A stale card (its item left while the decision was out) has a Dismiss.
struct DecisionMessage: View {
    let id: String
    let model: RequestsModel

    var body: some View {
        if let error = model.errors[id] {
            VStack(alignment: .leading, spacing: Theme.Spacing.gutterSm) {
                Text(error.message)
                    .textStyle(Theme.Typography.labelMd)
                    .foregroundStyle(Theme.softRed)
                    .fixedSize(horizontal: false, vertical: true)
                if model.isStale(id) {
                    Button("Dismiss") { model.dismissStale(id) }
                        .buttonStyle(SecondaryButtonStyle())
                }
            }
            .accessibilityElement(children: .contain)
        }
    }
}

/// A withdrawal request (design: manager_requests_mobile, first card).
struct RequestCard: View {
    let request: WithdrawalRequest
    let owner: Account?
    let model: RequestsModel
    let onApprove: () -> Void
    let onReject: () -> Void
    let onRelease: () -> Void

    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.gutterMd) {
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Spacing.gutterXs))
                                                      : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: Theme.Spacing.gutterSm))
            layout {
                Text(RequestsModel.ownerName(owner))
                    .textStyle(Theme.Typography.titleMd).foregroundStyle(Theme.onSurface)
                    .lineLimit(2)
                Text("Withdrawal").textStyle(Theme.Typography.labelSm).foregroundStyle(Theme.onSurfaceVariant)
                if !typeSize.isAccessibilitySize { Spacer(minLength: Theme.Spacing.gutterSm) }
                MoneyText(request.amount).textStyle(Theme.Typography.headlineMd).foregroundStyle(Theme.gold)
                    .lineLimit(1).minimumScaleFactor(0.5)
            }
            VStack(alignment: .leading, spacing: Theme.Spacing.gutterXs) {
                if !request.description.isEmpty {
                    Text(request.description).textStyle(Theme.Typography.bodyLg).foregroundStyle(Theme.onSurface)
                }
                Text(DisplayText.sentText(createdAt: request.createdAt, now: Date()))
                    .textStyle(Theme.Typography.labelSm).foregroundStyle(Theme.onSurfaceVariant)
                if let amounts = RequestsModel.ownerAmountsText(owner) {
                    Text(amounts).textStyle(Theme.Typography.labelSm).foregroundStyle(Theme.onSurfaceVariant).monospacedDigit()
                } else {
                    Text("This account could not be found.").textStyle(Theme.Typography.labelSm).foregroundStyle(Theme.onSurfaceVariant)
                }
            }
            if let owner, RequestsModel.exceedsBalance(request, owner: owner) {
                HStack(alignment: .top, spacing: Theme.Spacing.gutterSm) {
                    Image(systemName: "exclamationmark.circle").accessibilityHidden(true)
                    Text(RequestsModel.exceedsBalanceText(owner: owner))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .textStyle(Theme.Typography.labelMd)
                .foregroundStyle(Theme.onSoftRedContainer)
                .padding(Theme.Spacing.gutterMd)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.softRedContainer, in: RoundedRectangle(cornerRadius: Theme.Radius.md))
            }
            DecisionButtons(id: request.id, model: model,
                            approveLabel: RequestsModel.approveLabel(request, owner: owner),
                            rejectLabel: RequestsModel.rejectLabel(request, owner: owner),
                            onApprove: onApprove, onReject: onReject,
                            onTryAgain: { retry() }, onRelease: onRelease)
            DecisionMessage(id: request.id, model: model)
        }
        .padding(Theme.Spacing.gutterLg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
        .accessibilityElement(children: .contain)
    }

    private func retry() {
        let model = self.model, request = self.request
        Task {
            if model.lockedDecision(for: request.id) == .rejected { await model.reject(request, reason: model.keptReason(for: request.id)) }
            else { await model.approve(request) }
        }
    }
}
