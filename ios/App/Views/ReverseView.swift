import SwiftUI
import BankCore

/// The "Reverse entry" sheet (design: reverse_sheet_mobile). Says what will be reversed and whose account it is on,
/// requires a reason, and after the server answers says plainly what happened, including accounts left below zero.
struct ReverseView: View {
    let model: ReverseModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var reasonFocused: Bool
    @State private var confirmingClose = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.gutterLg) {
                header
                if model.state == .sent { sent } else { form }
            }
            .padding(.horizontal, Theme.Spacing.gutterXl)
            .padding(.bottom, Theme.Spacing.gutterXl)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.surfaceContainer)
        .interactiveDismissDisabled(!model.canDismiss || model.needsDismissWarning)
        .alert("Close without knowing?", isPresented: $confirmingClose) {
            Button("Keep trying", role: .cancel) {}
            Button("Close", role: .destructive) { dismiss() }
        } message: {
            Text(ReverseModel.dismissWarningText)
        }
        .onChange(of: model.state) { _, state in
            switch state {
            case .sent: AccessibilityNotification.Announcement(([model.successSentence] + model.negativeNotes).joined(separator: " ")).post()
            case .failed: if let m = model.failureMessage { AccessibilityNotification.Announcement(m).post() }
            default: break
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 420)
        #endif
    }

    private var header: some View {
        HStack {
            Text(model.state == .sent ? "Entry reversed" : "Reverse entry")
                .textStyle(Theme.Typography.titleMd)
                .foregroundStyle(Theme.onSurface)
                .accessibilityAddTraits(.isHeader)
            Spacer()
            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.onSurfaceVariant)
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(Theme.surfaceContainerHigh).frame(width: 32, height: 32))
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.cancelAction)        // Escape: the same close path, with its unknown-outcome warning
            .disabled(!model.canDismiss)
            .accessibilityLabel("Close")
        }
        .padding(.top, Theme.Spacing.gutterMd)
    }

    // MARK: form

    private var form: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.gutterLg) {
            VStack(alignment: .leading, spacing: Theme.Spacing.gutterXs) {
                Text("Reversing: \(model.summaryTitle)")
                    .textStyle(Theme.Typography.bodyLg)
                    .foregroundStyle(Theme.onSurface)
                    .monospacedDigit()
                ForEach(model.summaryLines, id: \.self) { line in
                    Text(line).textStyle(Theme.Typography.bodyMd).foregroundStyle(Theme.onSurfaceVariant)
                }
                ForEach(model.scopeNotes, id: \.self) { note in
                    Text(note).textStyle(Theme.Typography.bodyMd).foregroundStyle(Theme.onSurfaceVariant)
                }
            }
            .accessibilityElement(children: .combine)
            VStack(alignment: .leading, spacing: Theme.Spacing.gutterSm) {
                Text("Why are you reversing this?")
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
                    .disabled(!model.fieldsEnabled)
                    .opacity(model.state == .sending ? 0.7 : 1)
                    .accessibilityLabel("Why are you reversing this? Required")
                    .accessibilityHint(model.validationMessage ?? "")
                Text(model.ownerNotice)
                    .textStyle(Theme.Typography.labelSm)
                    .foregroundStyle(Theme.onSurfaceVariant)
                    .padding(.horizontal, Theme.Spacing.gutterXs)
            }
            if let message = model.validationMessage { banner(message, error: true) }
            if let unavailable = model.unavailableReason { banner(unavailable, error: true) }
            if let failure = model.failureMessage {
                banner(model.failureHint.map { failure + " " + $0 } ?? failure, error: true)
            }
            if let note = model.earlierAttemptNote { banner(note, error: false) }
            Button(role: .destructive) {
                reasonFocused = false
                Task { await model.send() }
            } label: {
                if model.state == .sending {
                    HStack(spacing: Theme.Spacing.gutterSm) { ProgressView().tint(Theme.onSoftRedContainer); Text("Reversing...") }
                } else {
                    Text(model.mayHaveBeenSent && model.failureMessage != nil ? "Try again" : "Reverse entry")
                }
            }
            .buttonStyle(DestructiveButtonStyle())
            .keyboardShortcut(.defaultAction)       // Return: the button itself, so disabled means Return does nothing
            .disabled(!model.canSend)
            .accessibilityHint(model.sendDisabledReason ?? "")
        }
    }

    // MARK: result

    private var sent: some View {
        VStack(spacing: Theme.Spacing.gutterLg) {
            Image(systemName: "arrow.uturn.backward.circle")
                .font(.system(size: 22, weight: .medium))
                .foregroundStyle(Theme.green)
                .frame(width: 48, height: 48)
                .background(Theme.greenContainer, in: Circle())
                .accessibilityHidden(true)
            Text(model.successSentence)
                .textStyle(Theme.Typography.bodyLg)
                .foregroundStyle(Theme.onSurface)
                .multilineTextAlignment(.center)
            ForEach(model.negativeNotes, id: \.self) { banner($0, error: true) }
            if let note = model.earlierAttemptNote { banner(note, error: false) }
            Button("Done") { dismiss() }.buttonStyle(PrimaryButtonStyle()).keyboardShortcut(.defaultAction)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, Theme.Spacing.gutterLg)
    }

    private func banner(_ text: String, error: Bool) -> some View {
        HStack(alignment: .top, spacing: Theme.Spacing.gutterMd) {
            Image(systemName: error ? "exclamationmark.circle" : "info.circle").accessibilityHidden(true)
            Text(text).textStyle(Theme.Typography.bodyMd).frame(maxWidth: .infinity, alignment: .leading)
        }
        .foregroundStyle(error ? Theme.onSoftRedContainer : Theme.onGoldContainer)
        .padding(Theme.Spacing.gutterLg)
        .background(error ? Theme.softRedContainer : Theme.goldContainer, in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
        .accessibilityElement(children: .combine)
    }

    private func close() {
        if model.needsDismissWarning { confirmingClose = true } else if model.canDismiss { dismiss() }
    }
}

#if DEBUG
private struct ReversePreview: View {
    @State private var model: ReverseModel
    init(reason: String = "") {
        let row = LedgerRow(id: "k_0", userId: "member-1", amount: Cents(value: 1_500), direction: .debit, type: .withdrawal, rawType: "withdrawal",
                            description: "Books", timestamp: Date(), businessDate: "2026-11-20", transferId: "k", balanceAfter: nil,
                            requestId: nil, reverses: nil, reversedBy: nil)
        let accounts = [Account(id: "member-1", displayName: "Robin", email: "robin@example.com", balance: Cents(value: 100_000), held: Cents(value: 0))]
        let m = ReverseModel(row: row, calls: PreviewBank(.normal), accounts: accounts, houseUid: "manager-1")
        m.reason = reason
        _model = State(initialValue: m)
    }
    var body: some View { ReverseView(model: model) }
}
#Preview("Empty") { ReversePreview() }
#Preview("Ready") { ReversePreview(reason: "Entered twice") }
#endif
