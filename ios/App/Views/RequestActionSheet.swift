import SwiftUI
import BankCore

/// The detail sheet every action on the Requests screen opens: all the detail, one sentence saying what Confirm will do,
/// a reason field where one is wanted, and Confirm / Cancel. The decisions are in `RequestActionSheetModel`.
struct RequestActionSheet: View {
    let model: RequestActionSheetModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var typeSize
    @FocusState private var reasonFocused: Bool

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.gutterLg) {
                Text(model.title)
                    .textStyle(Theme.Typography.titleMd)
                    .foregroundStyle(Theme.onSurface)
                    .accessibilityAddTraits(.isHeader)
                    .padding(.top, Theme.Spacing.gutterMd)
                details
                entries
                consequence
                if model.showsReason { reasonField }
                if let message = model.unavailableMessage { banner(message) }
                if let error = model.error { banner(error.message) }
                buttons
            }
            .padding(.horizontal, Theme.Spacing.gutterXl)
            .padding(.bottom, Theme.Spacing.gutterXl)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.surfaceContainer)
        .registersAsSendingSheet()
        .interactiveDismissDisabled(!model.canDismiss)
        .task { await model.loadEntries() }
        .onChange(of: model.isDone) { _, done in if done { dismiss() } }
        .onChange(of: model.error) { _, error in
            if let error { AccessibilityNotification.Announcement(error.message).post() }
        }
        .macSheetSize(height: 640)
    }

    // MARK: detail

    private var details: some View {
        VStack(spacing: 0) {
            ForEach(Array(model.lines.enumerated()), id: \.offset) { index, line in
                if index > 0 { Divider().overlay(Theme.outlineVariant) }
                lineView(line.label, line.value)
            }
        }
        .frame(maxWidth: .infinity)
        .background(Theme.surfaceContainerHigh, in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.lg))
    }

    private func lineView(_ label: String, _ value: String) -> some View {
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

    @ViewBuilder private var entries: some View {
        switch model.entries {
        case .loading:
            HStack(spacing: Theme.Spacing.gutterSm) {
                ProgressView().controlSize(.small)
                Text("Loading the entries").textStyle(Theme.Typography.labelMd).foregroundStyle(Theme.onSurfaceVariant)
            }
            .accessibilityElement(children: .combine)
        case .failed:
            Text("The entries could not be loaded. You can still confirm.")
                .textStyle(Theme.Typography.labelMd).foregroundStyle(Theme.onSurfaceVariant)
                .fixedSize(horizontal: false, vertical: true)
        case .loaded(let rows):
            if !rows.isEmpty {
                VStack(alignment: .leading, spacing: Theme.Spacing.gutterSm) {
                    Text("Entries it produced").textStyle(Theme.Typography.labelMd).foregroundStyle(Theme.onSurface)
                        .accessibilityAddTraits(.isHeader)
                    VStack(spacing: 0) {
                        ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                            if index > 0 { Divider().overlay(Theme.outlineVariant) }
                            LedgerRowView(row: row, style: .history)
                        }
                    }
                    .background(Theme.surfaceContainerHigh, in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.lg))
                }
            }
        }
    }

    private var consequence: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.gutterXs) {
            Text(model.consequence)
                .textStyle(Theme.Typography.bodyLg)
                .foregroundStyle(Theme.onGoldContainer)
                .fixedSize(horizontal: false, vertical: true)
            if model.action == .approveRate {
                Text(RequestsModel.rateTakesEffectText)
                    .textStyle(Theme.Typography.labelSm).foregroundStyle(Theme.onGoldContainer)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(Theme.Spacing.gutterLg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.goldContainer, in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
        .accessibilityElement(children: .combine)
    }

    // MARK: reason

    private var reasonLabel: String { model.needsReason ? "Why? Required" : "Reason (optional)" }

    private var reasonField: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.gutterSm) {
            Text(reasonLabel)
                .textStyle(Theme.Typography.labelMd)
                .foregroundStyle(Theme.onSurface)
                .padding(.horizontal, Theme.Spacing.gutterXs)
                .accessibilityHidden(true)
            TextField("", text: Binding(get: { model.reason }, set: { model.reason = $0 }),
                      prompt: Text("Enter a reason").foregroundStyle(Theme.onSurfaceVariant.opacity(0.6)), axis: .vertical)
                .lineLimit(1...4)
                .textStyle(Theme.Typography.bodyLg)
                .foregroundStyle(Theme.onSurface)
                .focused($reasonFocused)
                .padding(.horizontal, Theme.Spacing.gutterLg)
                .padding(.vertical, Theme.Spacing.gutterMd)
                .frame(minHeight: 50)
                .background(Theme.surfaceContainerHigh, in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
                .disabled(model.reasonLocked)
                .opacity(model.reasonLocked ? 0.7 : 1)
                .accessibilityLabel(reasonLabel)
                .accessibilityHint(model.reasonProblem ?? "")
            if let problem = model.reasonProblem, !model.reasonLocked {
                Text(problem).textStyle(Theme.Typography.labelSm).foregroundStyle(Theme.softRed)
                    .padding(.horizontal, Theme.Spacing.gutterXs)
            } else if let note = model.reasonNote, !model.reasonLocked {
                Text(note).textStyle(Theme.Typography.labelSm).foregroundStyle(Theme.onSurfaceVariant)
                    .padding(.horizontal, Theme.Spacing.gutterXs)
            } else if model.reasonLocked && !model.isSending {
                Text("This is the reason from the earlier try. It stays the same so the bank cannot do it twice.")
                    .textStyle(Theme.Typography.labelSm).foregroundStyle(Theme.onSurfaceVariant)
                    .padding(.horizontal, Theme.Spacing.gutterXs)
            }
        }
    }

    private func banner(_ text: String) -> some View {
        HStack(alignment: .top, spacing: Theme.Spacing.gutterMd) {
            Image(systemName: "exclamationmark.circle").accessibilityHidden(true)
            Text(text).textStyle(Theme.Typography.bodyMd).frame(maxWidth: .infinity, alignment: .leading)
        }
        .foregroundStyle(Theme.onSoftRedContainer)
        .padding(Theme.Spacing.gutterLg)
        .background(Theme.softRedContainer, in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
        .accessibilityElement(children: .combine)
    }

    // MARK: buttons

    private var isDestructive: Bool { model.action == .reject || model.action == .cancel || model.action == .rejectRate }

    private var confirmButton: some View {
        Button {
            reasonFocused = false
            Task { await model.confirm() }
        } label: {
            if model.isSending {
                HStack(spacing: Theme.Spacing.gutterSm) { ProgressView().controlSize(.small); Text("Confirm") }
            } else {
                Text("Confirm")
            }
        }
        .disabled(!model.canConfirm)
        .accessibilityHint(model.consequence)
    }

    private var buttons: some View {
        VStack(spacing: Theme.Spacing.gutterMd) {
            if isDestructive { confirmButton.buttonStyle(DestructiveButtonStyle()) }
            else { confirmButton.buttonStyle(PrimaryButtonStyle()) }
            Button("Cancel") { dismiss() }
                .buttonStyle(SecondaryButtonStyle())
                .keyboardShortcut(.cancelAction)
                .accessibilityHint("Close without changing anything")
                .disabled(!model.canDismiss)
        }
    }
}

#if DEBUG
private struct SheetPreview: View {
    @State private var model: RequestActionSheetModel
    init(_ action: RequestActionSheetModel.Action) {
        let bank = PreviewBank(.normal)
        let requests = RequestsModel(identity: PreviewBank.pat, reads: bank, calls: bank)
        requests.start()
        let robin = Account(id: "member-1", displayName: "Robin", email: "robin@example.com", balance: Cents(value: 5_000), held: Cents(value: 1_000))
        let t = Date(timeIntervalSinceNow: -86_400 * 3)
        let waiting = WithdrawalRequest(id: "req-1", userId: "member-1", amount: Cents(value: 1_000), description: "Game pass", status: .pending,
                                        createdAt: t, reason: nil, transferId: nil, reversedByTransferId: nil)
        let approved = WithdrawalRequest(id: "done-1", userId: "member-1", amount: Cents(value: 1_000), description: "Game pass", status: .approved,
                                         createdAt: t, reason: nil, transferId: "t-1", reversedByTransferId: nil,
                                         decidedAt: Date(timeIntervalSinceNow: -86_400), updatedAt: Date(timeIntervalSinceNow: -86_400), decidedBy: "manager-1")
        let rate = RateChange(id: "rc-1", status: .pending, currentPercent: Decimal(string: "2.00")!, proposedPercent: Decimal(string: "2.25")!,
                              benchmarkPercent: Decimal(string: "4.14")!, premiumPercent: Decimal(string: "-1.89")!, createdAt: t)
        switch action {
        case .approve, .reject: _model = State(initialValue: .init(action: action, request: waiting, owner: robin, requests: requests, reads: bank))
        case .undo, .cancel: _model = State(initialValue: .init(action: action, request: approved, owner: robin, requests: requests, reads: bank))
        case .approveRate, .rejectRate: _model = State(initialValue: .init(action: action, change: rate, requests: requests, reads: bank))
        }
    }
    var body: some View { RequestActionSheet(model: model) }
}
#Preview("Approve") { SheetPreview(.approve) }
#Preview("Reject") { SheetPreview(.reject) }
#Preview("Undo") { SheetPreview(.undo) }
#Preview("Cancel") { SheetPreview(.cancel) }
#Preview("Approve rate") { SheetPreview(.approveRate) }
#Preview("Reject rate") { SheetPreview(.rejectRate) }
#endif
