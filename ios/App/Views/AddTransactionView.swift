import SwiftUI
import BankCore

/// The "Add transaction" sheet (design: add_transaction_mobile, _confirm_, _success_ and _error_). Steps: form,
/// confirmation (the sentence says exactly what will be posted), sending, then added or failed. The account can be
/// changed only on the form; every field locks once the form is left.
struct AddTransactionView: View {
    let model: AddTransactionModel
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focus: Field?
    @State private var confirmingClose = false
    private enum Field { case amount, description }

    /// The bank's calendar, never the device's: the picker shows and returns Central days.
    private static let central = TimeZone(identifier: "America/Chicago")!
    private static var centralCalendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = central
        return c
    }

    var body: some View {
        ScrollView {
            VStack(spacing: Theme.Spacing.gutterLg) {
                header
                switch model.step {
                case .form: form
                case .confirm, .sending: confirmation
                case .sent: sent
                case .failed: failed
                }
            }
            .padding(.horizontal, Theme.Spacing.pageMargin)
            .padding(.bottom, Theme.Spacing.gutterXl)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
        }
        .scrollDismissesKeyboard(.interactively)
        .background(Theme.surfaceContainer)
        .presentationBackground(Theme.surfaceContainer)
        .presentationCornerRadius(Theme.Radius.xl)
        // While the call is out, or after an unknown outcome, only the close button (and its alert) can close the sheet.
        .registersAsSendingSheet()
        .interactiveDismissDisabled(!model.canDismiss || model.needsDismissWarning)
        .alert("Close without knowing?", isPresented: $confirmingClose) {
            Button("Keep trying", role: .cancel) {}
            Button("Close", role: .destructive) { dismiss() }
        } message: {
            Text(AddTransactionModel.dismissWarningText)
        }
        .onChange(of: model.step) { _, step in
            switch step {
            case .sent: AccessibilityNotification.Announcement(model.successSentence).post()
            case .failed: if let m = model.failureMessage { AccessibilityNotification.Announcement(m).post() }
            default: break
            }
        }
        .onChange(of: model.earlierAttemptNote) { _, new in
            if let new { AccessibilityNotification.Announcement(new).post() }
        }
        #if DEBUG
        .task { await debugDrive() }
        #endif
        #if os(macOS)
        .frame(width: 460, height: 620)
        #endif
    }

    // MARK: header

    private var title: String {
        switch model.step {
        case .form: return "Add transaction"
        case .confirm, .sending: return "Confirm transaction"
        case .sent, .failed: return ""
        }
    }

    private var header: some View {
        HStack {
            Text(title)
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
        VStack(spacing: Theme.Spacing.gutterLg) {
            field("Account") {
                Picker("Account", selection: Binding(get: { model.uid }, set: { model.uid = $0 })) {
                    ForEach(model.accounts, id: \.id) { a in
                        Text("\(a.displayName.isEmpty ? a.email : a.displayName) (\(Money.format(a.balance)))").tag(a.id)
                    }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .tint(Theme.onSurface)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            field("Type") {
                Picker("Type", selection: Binding(get: { model.type }, set: { model.type = $0 })) {
                    ForEach(AddTransactionModel.types, id: \.self) { Text(AddTransactionModel.title($0)).tag($0) }
                }
                .pickerStyle(.menu)
                .labelsHidden()
                .tint(Theme.onSurface)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            field("Amount") {
                HStack(spacing: Theme.Spacing.gutterXs) {
                    Text("$").textStyle(Theme.Typography.bodyLg).foregroundStyle(Theme.onSurfaceVariant).accessibilityHidden(true)
                    TextField("", text: Binding(get: { model.amountText }, set: { model.amountText = $0 }),
                              prompt: Text("0.00").foregroundStyle(Theme.onSurfaceVariant.opacity(0.5)))
                        .textStyle(Theme.Typography.bodyLg)
                        .foregroundStyle(amountIsBad ? Theme.softRed : Theme.onSurface)
                        .monospacedDigit()
                        .focused($focus, equals: .amount)
                        #if os(iOS)
                        .keyboardType(.decimalPad)
                        #endif
                        .accessibilityLabel("Amount in dollars")
                        .accessibilityHint(model.validationMessage ?? "")
                }
            }
            field("Description") {
                TextField("", text: Binding(get: { model.description }, set: { model.description = $0 }),
                          prompt: Text("Optional").foregroundStyle(Theme.onSurfaceVariant.opacity(0.5)))
                    .textStyle(Theme.Typography.bodyLg)
                    .foregroundStyle(Theme.onSurface)
                    .focused($focus, equals: .description)
                    .submitLabel(.done)
                    .onSubmit { focus = nil }
                    .accessibilityLabel("Description, optional")
            }
            field("Date (defaults to today)") {
                datePicker
            }
            if let message = model.validationMessage { notice(message, symbol: "exclamationmark.circle", error: true) }
            advisory
            earlierNote
            Button("Review") {
                focus = nil
                model.review()
            }
            .buttonStyle(PrimaryButtonStyle())
            // Return: the same button, form step only (`returnKeyReviews`). The confirmation, "Try again" and Done have no
            // Return key, so a held Return cannot walk Review, Add entry and Done.
            .keyboardShortcut(model.returnKeyReviews ? KeyboardShortcut.defaultAction : nil)
            .disabled(!model.canReview)
        }
    }

    private var amountIsBad: Bool {
        if case .badAmount = model.validation { return true }
        return false
    }

    /// The picker works in the bank's Central calendar and cannot reach tomorrow there; the model blocks it as well.
    private var datePicker: some View {
        let today = CentralDate.date(from: CentralDate.today(now: Date())) ?? Date()
        return HStack {
            DatePicker("Date", selection: Binding(
                get: { CentralDate.date(from: model.businessDate) ?? today },
                set: { model.businessDate = CentralDate.string(from: $0) }),
                       in: ...today.addingTimeInterval(11 * 3600), displayedComponents: .date)
                .labelsHidden()
                .environment(\.timeZone, Self.central)
                .environment(\.calendar, Self.centralCalendar)
                .tint(Theme.gold)
                .accessibilityLabel("Date, Central time")
            Spacer(minLength: 0)
        }
    }

    private func field<Content: View>(_ label: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.gutterSm) {
            Text(label)
                .textStyle(Theme.Typography.labelMd)
                .foregroundStyle(Theme.onSurfaceVariant)
                .padding(.horizontal, Theme.Spacing.gutterXs)
                .accessibilityHidden(true)
            content()
                .padding(.horizontal, Theme.Spacing.gutterLg)
                .frame(minHeight: 50)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.surfaceContainerHigh, in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
        }
    }

    // MARK: confirmation

    private var confirmation: some View {
        VStack(spacing: Theme.Spacing.gutterLg) {
            VStack(alignment: .leading, spacing: Theme.Spacing.gutterSm) {
                Text(model.confirmationSentence)
                    .textStyle(Theme.Typography.headlineMd)
                    .foregroundStyle(Theme.onSurface)
                    .fixedSize(horizontal: false, vertical: true)
                if let line = model.descriptionLine {
                    Text(line).textStyle(Theme.Typography.bodyMd).foregroundStyle(Theme.onSurfaceVariant)
                }
                ForEach(model.confirmationNotes, id: \.self) { note in
                    Text(note).textStyle(Theme.Typography.bodyMd).foregroundStyle(Theme.onSurfaceVariant)
                }
            }
            .padding(Theme.Spacing.gutterXl)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.surfaceContainerHigh, in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
            .accessibilityElement(children: .combine)     // one sentence, read as one
            advisory
            earlierNote
            let sending = model.step == .sending
            HStack(spacing: Theme.Spacing.gutterMd) {
                Button("Back") { model.back() }
                    .buttonStyle(SecondaryButtonStyle())
                    .disabled(sending)
                Button {
                    Task { await model.send() }
                } label: {
                    if sending {
                        HStack(spacing: Theme.Spacing.gutterSm) { ProgressView().tint(Theme.onGold); Text("Adding...") }
                    } else {
                        Text("Add entry")
                    }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(sending)
                .accessibilityLabel(sending ? "Adding the entry" : "Add entry")
            }
        }
    }

    // MARK: result

    private var sent: some View {
        VStack(spacing: Theme.Spacing.gutterLg) {
            resultIcon("checkmark.circle", tint: Theme.green, fill: Theme.greenContainer)
            VStack(spacing: Theme.Spacing.gutterXs) {
                Text("Transaction added").textStyle(Theme.Typography.titleMd).foregroundStyle(Theme.onSurface)
                Text(model.successSentence).textStyle(Theme.Typography.bodyMd).foregroundStyle(Theme.onSurfaceVariant)
                    .multilineTextAlignment(.center)
                if let after = model.sentBalanceAfter {
                    Text("\(model.accountName)'s balance after this entry was \(Money.format(after)).")
                        .textStyle(Theme.Typography.bodyMd).foregroundStyle(Theme.onSurfaceVariant).monospacedDigit()
                        .multilineTextAlignment(.center)
                }
            }
            .accessibilityElement(children: .combine)
            earlierNote
            VStack(spacing: Theme.Spacing.gutterSm) {
                Button("Done") { dismiss() }.buttonStyle(PrimaryButtonStyle())
                Button("Add another") { model.addAnother() }.buttonStyle(SecondaryButtonStyle())
            }
        }
        .padding(.top, Theme.Spacing.gutterLg)
    }

    private var failed: some View {
        VStack(spacing: Theme.Spacing.gutterLg) {
            resultIcon("exclamationmark.circle", tint: Theme.softRed, fill: Theme.softRedContainer)
            VStack(spacing: Theme.Spacing.gutterXs) {
                Text("Couldn't add transaction").textStyle(Theme.Typography.titleMd).foregroundStyle(Theme.onSurface)
                if let message = model.failureMessage {
                    Text(message).textStyle(Theme.Typography.bodyMd).foregroundStyle(Theme.softRed).multilineTextAlignment(.center)
                }
                if let hint = model.failureHint {
                    Text(hint).textStyle(Theme.Typography.bodyMd).foregroundStyle(Theme.onSurfaceVariant).multilineTextAlignment(.center)
                }
            }
            .accessibilityElement(children: .combine)
            earlierNote
            VStack(spacing: Theme.Spacing.gutterSm) {
                if model.mayHaveBeenSent {
                    Button("Try again") { Task { await model.send() } }.buttonStyle(PrimaryButtonStyle())
                    Button("Edit entry") { model.editEntry() }.buttonStyle(SecondaryButtonStyle())
                } else {
                    Button("Edit entry") { model.editEntry() }.buttonStyle(PrimaryButtonStyle())
                }
            }
        }
        .padding(.top, Theme.Spacing.gutterLg)
    }

    private func resultIcon(_ symbol: String, tint: Color, fill: Color) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 22, weight: .medium))
            .foregroundStyle(tint)
            .frame(width: 48, height: 48)
            .background(fill, in: Circle())
            .accessibilityHidden(true)
    }

    // MARK: notes

    @ViewBuilder private var advisory: some View {
        if let text = model.advisory { notice(text, symbol: "info.circle", error: false) }
    }

    /// Stays while an earlier attempt with an unknown outcome may exist beside this one, also on the result screens.
    @ViewBuilder private var earlierNote: some View {
        if let note = model.earlierAttemptNote { notice(note, symbol: "info.circle", error: false) }
    }

    private func notice(_ text: String, symbol: String, error: Bool) -> some View {
        HStack(alignment: .top, spacing: Theme.Spacing.gutterMd) {
            Image(systemName: symbol).accessibilityHidden(true)
            Text(text)
                .textStyle(Theme.Typography.bodyMd)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .foregroundStyle(error ? Theme.onSoftRedContainer : Theme.onGoldContainer)
        .padding(Theme.Spacing.gutterLg)
        .background(error ? Theme.softRedContainer : Theme.goldContainer, in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
        .accessibilityElement(children: .combine)
    }

    private func close() {
        if model.needsDismissWarning { confirmingClose = true } else if model.canDismiss { dismiss() }
    }

    #if DEBUG
    /// Screenshot launch arguments: `-addType <deposit|withdrawal|service_charge|interest>`, `-addAmount <text>`,
    /// `-addDescription <text>`, `-addDate <YYYY-MM-DD>` fill the form; `-addReview` goes to the confirmation and
    /// `-addSend` also sends.
    private func debugDrive() async {
        guard AppEnvironment.current == .emulator else { return }     // never posts money outside the emulators
        let args = DebugLaunch.arguments
        func value(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        if let t = value("-addType"), let type = EntryType(rawValue: t) { model.type = type }
        if let a = value("-addAmount") { model.amountText = a }
        if let d = value("-addDescription") { model.description = d }
        if let d = value("-addDate") { model.businessDate = d }
        if args.contains("-addReview") || args.contains("-addSend") {
            try? await Task.sleep(nanoseconds: 400_000_000)
            model.review()
            if args.contains("-addSend") {
                try? await Task.sleep(nanoseconds: 400_000_000)
                await model.send()
            }
        }
    }
    #endif
}

#if DEBUG
private struct AddTransactionPreview: View {
    @State private var model: AddTransactionModel
    init(amount: String = "", type: EntryType = .deposit, review: Bool = false) {
        let accounts = [Account(id: "member-1", displayName: "Robin", email: "robin@example.com", balance: Cents(value: 100_000), held: Cents(value: 2_000)),
                        Account(id: "member-2", displayName: "Sam", email: "sam@example.com", balance: Cents(value: 24_000), held: Cents(value: 0))]
        let m = AddTransactionModel(accounts: accounts, uid: "member-1", houseUid: "manager-1", calls: PreviewBank(.normal), locale: Locale(identifier: "en_US"))
        m.type = type
        m.amountText = amount
        m.description = amount.isEmpty ? "" : "Weekly allowance"
        if review { m.review() }
        _model = State(initialValue: m)
    }
    var body: some View { AddTransactionView(model: model) }
}
#Preview("Form") { AddTransactionPreview(amount: "25.00") }
#Preview("Confirm") { AddTransactionPreview(amount: "25.00", review: true) }
#Preview("Withdrawal above available") { AddTransactionPreview(amount: "990.00", type: .withdrawal) }
#endif
