import SwiftUI
import BankCore

/// The "Request withdrawal" sheet (design: request_withdrawal_mobile and its over, sending, sent and refused states).
/// The system decimal keypad stands in for the design's drawn keypad.
struct RequestWithdrawalView: View {
    let model: RequestWithdrawalModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focus: Field?
    @State private var confirmingClose = false
    private enum Field { case amount, description }

    var body: some View {
        ScrollView {
            VStack(spacing: Theme.Spacing.gutterLg) {
                header
                amountBlock
                descriptionBlock
                banner
                earlierNote
                actionButton
            }
            .padding(.horizontal, Theme.Spacing.pageMargin)
            .padding(.bottom, Theme.Spacing.gutterLg)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.surface)
        .registersAsSendingSheet()
        // While the call is out, or after an unknown outcome, only the close button (and its alert) can close the sheet.
        .interactiveDismissDisabled(!model.canDismiss || model.needsDismissWarning)
        .alert("Close without knowing?", isPresented: $confirmingClose) {
            Button("Keep trying", role: .cancel) {}
            Button("Close", role: .destructive) { dismiss() }
        } message: {
            Text(RequestWithdrawalModel.dismissWarningText)
        }
        .onChange(of: message?.text) { _, new in
            if let new { AccessibilityNotification.Announcement(new).post() }
        }
        .onChange(of: model.earlierAttemptNote) { _, new in
            if let new { AccessibilityNotification.Announcement(new).post() }
        }
        .task {
            #if DEBUG
            if AppEnvironment.current == .emulator, DebugLaunch.arguments.contains("-requestSend") {   // screenshots only
                try? await Task.sleep(nanoseconds: 400_000_000)
                await model.send()
                if let i = DebugLaunch.arguments.firstIndex(of: "-requestThenEditAmount"),
                   i + 1 < DebugLaunch.arguments.count {
                    try? await Task.sleep(nanoseconds: 300_000_000)
                    model.amountText = DebugLaunch.arguments[i + 1]
                    if DebugLaunch.arguments.contains("-requestThenSend") { await model.send() }
                }
            } else if model.amountText.isEmpty { focus = .amount }
            #else
            focus = .amount
            #endif
        }
        #if os(macOS)
        .frame(width: 440, height: 520)
        #endif
    }

    // MARK: parts

    private var header: some View {
        HStack {
            Text("Request withdrawal")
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

    private var amountColor: Color {
        switch model.validation {
        case .aboveAvailable, .badAmount: return Theme.softRed
        default: return Theme.gold
        }
    }

    private var amountBlock: some View {
        VStack(spacing: Theme.Spacing.gutterXs) {
            HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.gutterXs) {
                Text("$")
                    .textStyle(Theme.Typography.displayLgMobile)
                    .foregroundStyle(Theme.onSurfaceVariant)
                    .accessibilityHidden(true)
                TextField("", text: amountBinding, prompt: Text("0.00").foregroundStyle(Theme.onSurfaceVariant.opacity(0.5)))
                    .font(.largeTitle.weight(.bold))      // the input text ignores `textStyle`'s font; this scales with Dynamic Type
                    .foregroundStyle(amountColor)
                    .multilineTextAlignment(.leading)
                    .fixedSize()                           // sized to its text, so "$" and the amount centre together
                    .focused($focus, equals: .amount)
                    #if os(iOS)
                    .keyboardType(.decimalPad)
                    #endif
                    .accessibilityLabel("Amount in dollars")
                    .accessibilityHint(model.validationMessage ?? "")
            }
            .monospacedDigit()
            .lineLimit(1)
            .frame(maxWidth: .infinity)
            .opacity(model.state == .sending ? 0.7 : 1)
            Text("Available: \(Money.format(model.available))")
                .textStyle(Theme.Typography.bodyMd)
                .foregroundStyle(Theme.onSurfaceVariant)
                .monospacedDigit()
                .accessibilityLabel("Available: \(DisplayText.spoken(model.available))")
        }
        .padding(.top, Theme.Spacing.gutterLg)
        .contentShape(Rectangle())
        .onTapGesture { if model.fieldsEnabled { focus = .amount } }
        .disabled(!model.fieldsEnabled)
    }

    private var descriptionBlock: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.gutterSm) {
            Text("What's it for?")
                .textStyle(Theme.Typography.labelMd)
                .foregroundStyle(Theme.onSurfaceVariant)
                .padding(.horizontal, Theme.Spacing.gutterXs)
                .accessibilityHidden(true)
            TextField("", text: descriptionBinding, prompt: Text("Birthday gift").foregroundStyle(Theme.onSurfaceVariant.opacity(0.5)))
                .textStyle(Theme.Typography.bodyLg)
                .foregroundStyle(Theme.onSurface)
                .focused($focus, equals: .description)
                .submitLabel(.done)
                .onSubmit { focus = nil }
                .padding(.horizontal, Theme.Spacing.gutterLg)
                .frame(minHeight: 50)
                .background(Theme.surfaceContainerHigh, in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
                .accessibilityLabel("What's it for?")
                .disabled(!model.fieldsEnabled)
                .opacity(model.state == .sending ? 0.7 : 1)
        }
    }

    private struct Banner { let text: String; let kind: Kind; enum Kind { case error, success } }

    private var message: Banner? {
        if model.state == .sent {
            let amount = model.parsedAmount.map { " for \(Money.format($0))" } ?? ""
            return Banner(text: "Request sent to your banker\(amount).", kind: .success)
        }
        if let f = model.failureMessage {
            return Banner(text: model.failureHint.map { f + " " + $0 } ?? f, kind: .error)
        }
        if let v = model.validationMessage { return Banner(text: v, kind: .error) }
        return nil
    }

    @ViewBuilder private var banner: some View {
        if let m = message {
            let ok = m.kind == .success
            HStack(alignment: .top, spacing: Theme.Spacing.gutterMd) {
                Image(systemName: ok ? "checkmark.circle" : "exclamationmark.circle")
                    .accessibilityHidden(true)
                Text(m.text)
                    .textStyle(Theme.Typography.bodyMd)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .foregroundStyle(ok ? Theme.onGreenContainer : Theme.onSoftRedContainer)
            .padding(Theme.Spacing.gutterLg)
            .background(ok ? Theme.greenContainer : Theme.softRedContainer, in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
            .accessibilityElement(children: .combine)
        }
    }

    /// Stays while an earlier attempt with an unknown outcome may exist, also on the sent screen.
    @ViewBuilder private var earlierNote: some View {
        if let note = model.earlierAttemptNote {
            HStack(alignment: .top, spacing: Theme.Spacing.gutterMd) {
                Image(systemName: "info.circle").accessibilityHidden(true)
                Text(note)
                    .textStyle(Theme.Typography.bodyMd)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .foregroundStyle(Theme.onGoldContainer)
            .padding(Theme.Spacing.gutterLg)
            .background(Theme.goldContainer, in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
            .accessibilityElement(children: .combine)
        }
    }

    @ViewBuilder private var actionButton: some View {
        if model.state == .sent {
            Button("Done") { dismiss() }
                .buttonStyle(PrimaryButtonStyle())
        } else {
            Button {
                focus = nil
                Task { await model.send() }
            } label: {
                if model.state == .sending {
                    HStack(spacing: Theme.Spacing.gutterSm) { ProgressView().tint(Theme.onGold); Text("Sending...") }
                } else {
                    Text(model.mayHaveBeenSent && model.failureMessage != nil ? "Try again" : "Send request")
                }
            }
            .buttonStyle(PrimaryButtonStyle())
            // Return: the same button, only for a fresh first attempt (`returnKeySends`); not "Try again", not Done, and a
            // held Return sends once because the state leaves `.editing` at the first press.
            .keyboardShortcut(model.returnKeySends ? KeyboardShortcut.defaultAction : nil)
            .disabled(!model.canSend)
            .accessibilityHint(model.sendDisabledReason ?? "")
        }
    }

    // MARK: actions

    private func close() {
        if model.needsDismissWarning { confirmingClose = true } else if model.canDismiss { dismiss() }
    }

    private var amountBinding: Binding<String> { Binding(get: { model.amountText }, set: { model.amountText = $0 }) }
    private var descriptionBinding: Binding<String> { Binding(get: { model.description }, set: { model.description = $0 }) }
}

#if DEBUG
private struct RequestPreview: View {
    @State private var model: RequestWithdrawalModel
    init(amount: String = "", text: String = "") {
        let m = RequestWithdrawalModel(available: Cents(value: 98_000), calls: PreviewBank(.normal), locale: Locale(identifier: "en_US"))
        m.amountText = amount
        m.description = text
        _model = State(initialValue: m)
    }
    var body: some View { RequestWithdrawalView(model: model) }
}
#Preview("Empty") { RequestPreview() }
#Preview("Ready") { RequestPreview(amount: "20.00", text: "Birthday gift") }
#Preview("Over") { RequestPreview(amount: "1050.00", text: "Birthday gift") }
#endif
