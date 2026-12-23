import SwiftUI
import BankCore

/// Manager Settings (design: manager_settings_mobile): how the interest rate is made up and a new Fed funds premium,
/// registration, statements, then the account rows shared with Profile. Each section has its own loading and error
/// state. Sign out waits while a send is out (`SettingsModel.canSignOut`). Nothing here locks navigation, not even a statements send that takes minutes.
struct SettingsView: View {
    let model: SettingsModel
    let profile: ProfileModel
    var photoURL: URL?
    /// Opens the Requests tab, where a proposed rate change waits for approval.
    var onOpenRequests: () -> Void = {}

    @State private var confirmingPropose = false
    @State private var registrationTarget: Bool?
    @State private var confirmingStatements = false
    @FocusState private var premiumFocused: Bool

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                    Text("Settings")
                        .textStyle(Theme.Typography.headlineLgMobile)
                        .foregroundStyle(Theme.onSurface)
                        .accessibilityAddTraits(.isHeader)
                    interestSection
                    registrationSection
                    statementsSection.id("statements")
                    accountSection.id("account")
                }
                .padding(.horizontal, Theme.Spacing.pageMargin)
                .padding(.vertical, Theme.Spacing.gutterLg)
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Theme.surface)
            .task { await debugActions(proxy) }
        }
        .onAppear { model.start() }
        .onDisappear { model.stop() }
        .task { await profile.refreshNotifications() }
    }

    // MARK: sections

    private func section<Content: View>(_ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.gutterSm) {
            Text(title)
                .textStyle(Theme.Typography.titleMd).foregroundStyle(Theme.onSurface)
                .padding(.horizontal, Theme.Spacing.gutterXs)
                .accessibilityAddTraits(.isHeader)
            content()
        }
    }

    private func inlineError(_ error: BankError, title: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.gutterSm) {
            Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Theme.softRed).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: Theme.Spacing.gutterXs) {
                Text(title).textStyle(Theme.Typography.titleMd).foregroundStyle(Theme.onSurface)
                Text(ErrorStateView.message(for: error)).textStyle(Theme.Typography.bodyMd).foregroundStyle(Theme.onSurfaceVariant)
                Button("Retry") { model.retryFailed() }
                    .buttonStyle(.plain).textStyle(Theme.Typography.labelLg).foregroundStyle(Theme.gold).frame(minHeight: 44)
            }
            Spacer(minLength: 0)
        }
        .padding(Theme.Spacing.gutterLg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
        .accessibilityElement(children: .contain)
    }

    // MARK: Interest

    @ViewBuilder private var interestSection: some View {
        section("Interest rate") {
            switch model.interest {
            case .loading:
                SkeletonRows(rows: 3)
            case .failed(let e):
                inlineError(e, title: "Couldn't load the interest rate")
            case .loaded(let b):
                VStack(alignment: .leading, spacing: Theme.Spacing.gutterMd) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("Rate in force").textStyle(Theme.Typography.bodyMd).foregroundStyle(Theme.onSurfaceVariant)
                        Spacer(minLength: Theme.Spacing.gutterSm)
                        Text(b.rateText).textStyle(Theme.Typography.headlineMd).foregroundStyle(Theme.gold).monospacedDigit()
                    }
                    .accessibilityElement(children: .combine)
                    VStack(spacing: 1) {
                        fedRateRow(b)
                        premiumRow
                    }
                    .background(Theme.outlineVariant)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.md))
                    interestFeedback
                    HStack(alignment: .center, spacing: Theme.Spacing.gutterMd) {
                        Text("Changing this creates a proposal in Requests.")
                            .textStyle(Theme.Typography.labelSm).foregroundStyle(Theme.onSurfaceVariant)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: Theme.Spacing.gutterSm)
                        Button { proposeTapped() } label: {
                            if model.isProposing { ProgressView().controlSize(.small).frame(minHeight: 20) } else { Text("Propose") }
                        }
                        .buttonStyle(CompactPrimaryButtonStyle())
                        .disabled(!model.canPropose)
                        .accessibilityLabel(model.isProposing ? "Proposing" : "Propose Fed funds premium")
                    }
                }
                .padding(Theme.Spacing.gutterLg)
                .frame(maxWidth: .infinity, alignment: .leading)
                .card()
                .confirmationDialog(model.proposeQuestion, isPresented: $confirmingPropose, titleVisibility: .visible) {
                    Button("Propose") { Task { _ = await model.proposePremium() } }
                    Button("Cancel", role: .cancel) {}
                }
            }
        }
    }

    private func fedRateRow(_ b: RateBreakdown) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Fed rate").textStyle(Theme.Typography.bodyMd).foregroundStyle(Theme.onSurfaceVariant)
            Spacer(minLength: Theme.Spacing.gutterSm)
            VStack(alignment: .trailing, spacing: 0) {
                Text(b.fedRateText).textStyle(Theme.Typography.bodyMd).foregroundStyle(Theme.onSurface).monospacedDigit()
                if let date = b.fedRateDateText {
                    Text(date).textStyle(Theme.Typography.labelSm).foregroundStyle(Theme.onSurfaceVariant)
                }
            }
        }
        .padding(.horizontal, Theme.Spacing.gutterMd).padding(.vertical, Theme.Spacing.gutterSm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surfaceContainerHigh)
        .accessibilityElement(children: .combine)
    }

    private var premiumRow: some View {
        HStack(spacing: Theme.Spacing.gutterMd) {
            Text("Fed funds premium").textStyle(Theme.Typography.bodyMd).foregroundStyle(Theme.onSurface)
                .accessibilityHidden(true)
            Spacer(minLength: Theme.Spacing.gutterSm)
            HStack(spacing: Theme.Spacing.gutterXs) {
                premiumField
                Text("%").textStyle(Theme.Typography.bodyMd).foregroundStyle(Theme.onSurfaceVariant).accessibilityHidden(true)
            }
        }
        .padding(.horizontal, Theme.Spacing.gutterMd).padding(.vertical, Theme.Spacing.gutterSm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.surfaceContainerHigh)
    }

    private var premiumField: some View {
        @Bindable var model = model
        return TextField("0.00", text: $model.premiumText)
            .textStyle(Theme.Typography.bodyMd)
            .foregroundStyle(Theme.onSurface)
            .monospacedDigit()
            .multilineTextAlignment(.trailing)
            .focused($premiumFocused)
            .disabled(model.isProposing)
            #if os(iOS)
            .keyboardType(.numbersAndPunctuation)
            #endif
            .autocorrectionDisabled()
            .padding(.horizontal, Theme.Spacing.gutterSm).padding(.vertical, Theme.Spacing.gutterXs)
            .frame(minHeight: 36).frame(width: 96)
            .background(Theme.surfaceContainer, in: RoundedRectangle(cornerRadius: Theme.Radius.sm))
            .overlay(RoundedRectangle(cornerRadius: Theme.Radius.sm).stroke(premiumFocused ? Theme.gold : Theme.outline, lineWidth: 1))
            .accessibilityLabel("Fed funds premium, percent")
            .accessibilityHint("A number from minus 20 to 20 with at most two decimals. It may be negative.")
    }

    @ViewBuilder private var interestFeedback: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.gutterSm) {
            if let problem = model.premiumProblem {
                Text(problem).textStyle(Theme.Typography.labelMd).foregroundStyle(Theme.softRed)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let preview = model.previewText {
                Text(preview).textStyle(Theme.Typography.labelMd).foregroundStyle(Theme.onSurfaceVariant).monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityElement(children: .combine)
            }
            if let waiting = model.pendingChangeText {
                note(waiting, symbol: "hourglass", tint: Theme.onGoldContainer, background: Theme.goldContainer) {
                    Button("Open Requests", action: onOpenRequests).buttonStyle(.plain)
                        .textStyle(Theme.Typography.labelMd).foregroundStyle(Theme.gold).frame(minHeight: 44)
                }
            }
            if let earlier = model.earlierProposalNote {
                note(earlier, symbol: "exclamationmark.circle", tint: Theme.onGoldContainer, background: Theme.goldContainer) {}
            }
            if let result = model.premiumResultText {
                note(result, symbol: "checkmark.circle.fill", tint: Theme.onGreenContainer, background: Theme.greenContainer) {
                    if model.offersRequests {
                        Button("Go to Requests", action: onOpenRequests).buttonStyle(.plain)
                            .textStyle(Theme.Typography.labelMd).foregroundStyle(Theme.gold).frame(minHeight: 44)
                    }
                }
            }
            if let failure = model.premiumFailureText {
                note(failure, symbol: "exclamationmark.circle.fill", tint: Theme.onSoftRedContainer, background: Theme.softRedContainer) {}
            }
        }
    }

    private func note<Extra: View>(_ text: String, symbol: String, tint: Color, background: Color,
                                   @ViewBuilder extra: () -> Extra) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top, spacing: Theme.Spacing.gutterSm) {
                Image(systemName: symbol).accessibilityHidden(true)
                Text(text).fixedSize(horizontal: false, vertical: true)
            }
            extra()
        }
        .textStyle(Theme.Typography.labelMd)
        .foregroundStyle(tint)
        .padding(Theme.Spacing.gutterMd)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(background, in: RoundedRectangle(cornerRadius: Theme.Radius.md))
    }

    private func proposeTapped() {
        premiumFocused = false
        if model.proposalNeedsConfirmation { confirmingPropose = true } else { Task { _ = await model.proposePremium() } }
    }

    // MARK: Registration

    @ViewBuilder private var registrationSection: some View {
        section("Registration") {
            switch model.bank {
            case .loading:
                SkeletonRows(rows: 1)
            case .failed(let e):
                inlineError(e, title: "Couldn't load registration")
            case .loaded:
                VStack(alignment: .leading, spacing: Theme.Spacing.gutterSm) {
                    HStack(spacing: Theme.Spacing.gutterMd) {
                        Text("Open registration").textStyle(Theme.Typography.bodyLg).foregroundStyle(Theme.onSurface)
                        Spacer(minLength: Theme.Spacing.gutterSm)
                        if model.isChangingRegistration { ProgressView().controlSize(.small) }
                        Toggle("Open registration", isOn: Binding(
                            get: { model.registrationOpen ?? false },
                            set: { registrationTarget = $0 }))   // asks first; the switch keeps showing the bank's value
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .tint(Theme.green)
                            .disabled(model.isChangingRegistration)
                            .accessibilityLabel("Open registration")
                            .accessibilityValue(model.registrationOpen == true ? "On" : "Off")
                    }
                    Text("When open, anyone who signs in with Google gets an account.")
                        .textStyle(Theme.Typography.bodyMd).foregroundStyle(Theme.onSurfaceVariant)
                    if let failure = model.registrationFailureText {
                        note(failure, symbol: "exclamationmark.circle.fill", tint: Theme.onSoftRedContainer, background: Theme.softRedContainer) {}
                    }
                }
                .padding(Theme.Spacing.gutterLg)
                .frame(maxWidth: .infinity, alignment: .leading)
                .card()
                .alert(registrationTarget.map { SettingsModel.registrationQuestion(opening: $0) } ?? "", isPresented: Binding(
                    get: { registrationTarget != nil }, set: { if !$0 { registrationTarget = nil } })) {
                    Button(registrationTarget == true ? "Open registration" : "Close registration") {
                        if let target = registrationTarget { Task { await model.setRegistration(target) } }
                        registrationTarget = nil
                    }
                    Button("Cancel", role: .cancel) { registrationTarget = nil }
                }
            }
        }
    }

    // MARK: Statements

    @ViewBuilder private var statementsSection: some View {
        section("Statements") {
            VStack(alignment: .leading, spacing: Theme.Spacing.gutterMd) {
                monthRow
                if model.isSendingStatements {
                    HStack(spacing: Theme.Spacing.gutterSm) {
                        ProgressView().controlSize(.small)
                        Text("Sending \(model.selectedMonth.title) statements. This can take a few minutes; you can use the rest of the app.")
                            .textStyle(Theme.Typography.bodyMd).foregroundStyle(Theme.onSurfaceVariant)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .accessibilityElement(children: .combine)
                } else if model.statementsOutcomeUnknown {
                    if let failure = model.statementsFailureText {
                        note(failure, symbol: "exclamationmark.circle.fill", tint: Theme.onSoftRedContainer, background: Theme.softRedContainer) {}
                    }
                    Button("Try again") { Task { await model.sendStatements() } }.buttonStyle(SecondaryButtonStyle())
                    Button("Start a new request") { model.startNewStatementsRequest() }
                        .buttonStyle(.plain).textStyle(Theme.Typography.labelMd).foregroundStyle(Theme.gold).frame(minHeight: 44)
                } else {
                    Button("Send statements now") { confirmingStatements = true }
                        .buttonStyle(SecondaryButtonStyle())
                        .disabled(!model.canSendStatements)
                    if let failure = model.statementsFailureText {
                        note(failure, symbol: "exclamationmark.circle.fill", tint: Theme.onSoftRedContainer, background: Theme.softRedContainer) {}
                    }
                }
                statementsResult
            }
            .padding(Theme.Spacing.gutterLg)
            .frame(maxWidth: .infinity, alignment: .leading)
            .card()
            .confirmationDialog(model.sendQuestion, isPresented: $confirmingStatements, titleVisibility: .visible) {
                Button("Send now") { Task { await model.sendStatements() } }
                Button("Cancel", role: .cancel) {}
            }
        }
    }

    private var monthRow: some View {
        @Bindable var model = model
        return HStack {
            Text("Month").textStyle(Theme.Typography.bodyLg).foregroundStyle(Theme.onSurface)
            Spacer(minLength: Theme.Spacing.gutterSm)
            Picker("Month", selection: $model.selectedMonth) {
                ForEach(model.statementMonths, id: \.self) { Text($0.title).tag($0) }
            }
            .pickerStyle(.menu)
            .tint(Theme.gold)
            .disabled(!model.canChooseMonth)
        }
    }

    @ViewBuilder private var statementsResult: some View {
        if let replay = model.statementsReplayText {
            note(replay, symbol: "info.circle", tint: Theme.onSurface, background: Theme.surfaceContainerHigh) {}
        } else if let summary = model.statementsSummary {
            VStack(alignment: .leading, spacing: Theme.Spacing.gutterSm) {
                Text(summary).textStyle(Theme.Typography.labelLg).foregroundStyle(Theme.onSurface)
                    .accessibilityAddTraits(.isHeader)
                let lines = model.statementLines
                if !lines.isEmpty {
                    VStack(spacing: 1) {
                        ForEach(lines, id: \.uid) { line in
                            HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.gutterMd) {
                                Text(line.name).textStyle(Theme.Typography.bodyMd).foregroundStyle(Theme.onSurface)
                                Spacer(minLength: Theme.Spacing.gutterSm)
                                Text(line.detail).textStyle(Theme.Typography.labelMd)
                                    .foregroundStyle(color(line.status))
                                    .multilineTextAlignment(.trailing)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(.horizontal, Theme.Spacing.gutterMd).padding(.vertical, Theme.Spacing.gutterSm)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Theme.surfaceContainerHigh)
                            .accessibilityElement(children: .combine)
                        }
                    }
                    .background(Theme.outlineVariant)
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.md))
                }
                if case .failed = model.accounts {
                    Text("Names are not available right now.").textStyle(Theme.Typography.labelSm).foregroundStyle(Theme.onSurfaceVariant)
                }
            }
        }
    }

    private func color(_ s: StatementLine.Status) -> Color {
        switch s {
        case .sent: Theme.green
        case .skipped: Theme.onSurfaceVariant
        case .failed: Theme.softRed
        }
    }

    // MARK: Account

    private var accountSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.gutterLg) {
            AccountHeaderCard(name: profile.name, email: profile.email, photoURL: photoURL)
            RowGroup {
                NotificationsRow(text: profile.notificationText, action: profile.notificationAction, onAction: { NotificationSettings.perform(profile) })
                VersionRow(text: profile.versionText)
                if let environment = profile.environmentText { EnvironmentRow(name: environment) }
            }
            SignOutButton(isRunning: profile.isSigningOut, blockedHint: model.signOutBlockedHint) { Task { await profile.signOut() } }
        }
    }

    // MARK: screenshots

    private func debugActions(_ proxy: ScrollViewProxy) async {
        #if DEBUG
        guard AppEnvironment.current == .emulator else { return }
        let args = DebugLaunch.arguments
        func value(_ flag: String) -> String? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return args[i + 1]
        }
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        if let text = value("-settingsPremium") { model.premiumText = text }
        if args.contains("-settingsConfirmStatements") { confirmingStatements = true }
        if args.contains("-settingsSendStatements") { await model.sendStatements() }
        if let id = value("-settingsScroll") {
            try? await Task.sleep(nanoseconds: 800_000_000)
            withAnimation { proxy.scrollTo(id, anchor: .top) }
        }
        #endif
    }
}

/// The small gold button beside a hint (design: "Propose").
private struct CompactPrimaryButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .textStyle(Theme.Typography.labelMd)
            .foregroundStyle(Theme.onGold)
            .padding(.horizontal, Theme.Spacing.gutterLg)
            .padding(.vertical, Theme.Spacing.gutterSm)
            .frame(minWidth: 88, minHeight: 44)
            .background(Theme.gold.opacity(isEnabled ? 1 : 0.4), in: RoundedRectangle(cornerRadius: Theme.Radius.lg))
            .opacity(configuration.isPressed ? 0.85 : 1)
    }
}

#if DEBUG
#Preview("Settings") {
    let bank = PreviewBank(.normal)
    SettingsView(model: SettingsModel(identity: PreviewBank.pat, reads: bank, calls: bank),
                 profile: ProfileModel(identity: PreviewBank.pat, reads: bank, session: PreviewSigningOut(),
                                       notifications: PreviewNotificationStatus(),
                                       info: AppInfo(version: "1.0", build: "14", environmentName: nil)))
}
#Preview("Settings, reads fail") {
    let bank = PreviewBank(.failing)
    SettingsView(model: SettingsModel(identity: PreviewBank.pat, reads: bank, calls: bank),
                 profile: ProfileModel(identity: PreviewBank.pat, reads: bank, session: PreviewSigningOut(),
                                       notifications: PreviewNotificationStatus(),
                                       info: AppInfo(version: "1.0", build: "14", environmentName: "Stage")))
}
#endif
