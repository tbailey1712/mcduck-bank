import SwiftUI
import BankCore

/// Member Home: identity card, balance, 2 by 2 summary, pending requests, recent activity.
struct HomeView: View {
    let model: HomeModel
    var photoURL: URL?
    var onSeeAll: () -> Void = {}
    /// Set when a manager is looking at a customer: "Add transaction" takes the place of "Request withdrawal".
    var onAddTransaction: (() -> Void)?
    /// False while the list of accounts the sheet needs is not available.
    var canAddTransaction = true
    /// Shown directly under the account summary once it has loaded (the manager's customer page puts the interest switch here).
    var accountFooter: AnyView? = nil
    /// Set for a manager: entries that can be reversed get a "Reverse" action in their detail.
    var reverse: ReverseSupport? = nil
    @State private var requestModel: RequestWithdrawalModel?
    @State private var selected: LedgerRow?
    #if DEBUG
    @State private var debugDone = false
    #endif

    var body: some View {
        ScrollViewReader { proxy in
        ScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                if model.isOwner { BrandTitle() }     // a manager looking at a customer is already under the customer's name
                accountSection
                if case .loaded = model.account {
                    accountFooter
                    pendingSection
                    recentSection.id("recent")
                }
            }
            .padding(.horizontal, Theme.Spacing.pageMargin)
            .padding(.vertical, Theme.Spacing.gutterLg)
            .frame(maxWidth: 640)
            .frame(maxWidth: .infinity)
        }
        .background(Theme.surface)
        .sheet(isPresented: Binding(get: { requestModel != nil }, set: { if !$0 { requestModel = nil } })) {
            if let requestModel { RequestWithdrawalView(model: requestModel) }
        }
        #if DEBUG
        // `-homeScrolled` (screenshots only): scroll to the Recent section once it has loaded.
        .onChange(of: model.canRequestWithdrawal) { _, can in openRequestForScreenshot(can) }
        .onChange(of: model.recent) { _, value in
            openRecentForScreenshot(value)
            if case .loaded = value, DebugLaunch.arguments.contains("-homeScrolled") {
                Task { try? await Task.sleep(nanoseconds: 300_000_000); proxy.scrollTo("recent", anchor: .top) }
            }
        }
        #endif
        }
    }

    #if DEBUG
    /// Screenshot launch argument: `-openRecentIndex <n>` opens the details of the n-th recent row (from 0) once the list has loaded.
    private func openRecentForScreenshot(_ value: Loadable<[LedgerRow]>) {
        let args = DebugLaunch.arguments
        guard case .loaded(let rows) = value, !debugDone, selected == nil,
              let i = args.firstIndex(of: "-openRecentIndex"), i + 1 < args.count, let n = Int(args[i + 1]), rows.indices.contains(n)
        else { return }
        debugDone = true
        Task { try? await Task.sleep(nanoseconds: 400_000_000); selected = rows[n] }
    }

    /// Screenshot launch arguments: `-openRequestWithdrawal` opens the sheet once Home allows it; `-requestAmount <text>` and
    /// `-requestDescription <text>` pre-fill it; `-requestSend` (read by the sheet) sends once it is up;
    /// `-requestForceAvailableCents <n>` lets the form accept more than is available so the server refuses;
    /// `-requestTimeoutOnce` makes the first send time out; `-requestThenEditAmount <text>` (sheet) edits after a failure.
    private func openRequestForScreenshot(_ can: Bool) {
        let args = DebugLaunch.arguments
        var forced: Cents?
        if let i = args.firstIndex(of: "-requestForceAvailableCents"), i + 1 < args.count, let v = Int(args[i + 1]) { forced = Cents(value: v) }
        let timeoutOnce = args.contains("-requestTimeoutOnce")
        guard can, requestModel == nil, args.contains("-openRequestWithdrawal"),
              let m = model.makeRequestWithdrawalModel(forcingAvailable: forced, wrapCalls: { timeoutOnce ? FirstCreateTimesOut($0) : $0 })
        else { return }
        if let i = args.firstIndex(of: "-requestAmount"), i + 1 < args.count { m.amountText = args[i + 1] }
        if let i = args.firstIndex(of: "-requestDescription"), i + 1 < args.count { m.description = args[i + 1] }
        requestModel = m
    }
    #endif

    // MARK: Account

    @ViewBuilder private var accountSection: some View {
        switch model.account {
        case .loading:
            VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                SkeletonBar(width: 112, height: 32, onCard: false)
                balanceSkeleton
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(model.isOwner ? "Loading your account" : "Loading the account")
        case .failed(let error):
            VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                if model.isOwner {      // a customer's screen is already titled with the customer's name
                    Text(model.identity.displayName)
                        .textStyle(Theme.Typography.headlineLgMobile)
                        .foregroundStyle(Theme.onSurface)
                }
                ErrorStateView(title: model.isOwner ? "Couldn't load your account" : "Couldn't load this account",
                               message: ErrorStateView.message(for: error, offlineSuffix: model.isOwner ? " Your balance is safe." : " The balance is safe."),
                               retry: model.retry)
            }
        case .loaded(let account):
            IdentityCard(name: model.isOwner ? model.identity.displayName : (account.displayName.trimmingCharacters(in: .whitespaces).isEmpty ? account.email : account.displayName),
                         email: account.email,
                         role: model.isOwner ? model.identity.role : .member,
                         rateText: model.rateText,
                         photoURL: photoURL)
            VStack(spacing: Theme.Spacing.gutterSm) {
                balanceCard(account)
                SummaryGrid(summary: model.summary, pending: model.pendingAmount, retry: model.retry)
            }
        }
    }

    private var balanceSkeleton: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.gutterMd) {
            SkeletonBar(width: 64, height: 16)
            SkeletonBar(width: 176, height: 40)
            SkeletonBar(width: 128, height: 16)
            SkeletonBar(height: 48)
        }
        .padding(Theme.Spacing.gutterXl)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private func balanceCard(_ account: Account) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.gutterLg) {
            VStack(alignment: .leading, spacing: Theme.Spacing.gutterXs) {
                Text(account.balance.value == 0 && isFresh ? "Balance" : "Current Balance")
                    .textStyle(Theme.Typography.labelMd)
                    .foregroundStyle(Theme.onSurfaceVariant)
                MoneyText(account.balance)
                    .textStyle(Theme.Typography.displayLgMobile)
                    .foregroundStyle(Theme.gold)
                    .lineLimit(1)
                    .minimumScaleFactor(0.3)
                    .accessibilityLabel("Balance, \(DisplayText.spoken(account.balance))")
                MoneyText(text: "Available " + Money.format(account.available),
                          spoken: "Available, " + DisplayText.spoken(account.available))
                    .textStyle(Theme.Typography.bodyMd)
                    .foregroundStyle(Theme.onSurfaceVariant)
                    .lineLimit(1)
                    .minimumScaleFactor(0.6)
            }
            if let onAddTransaction {
                Button("Add transaction", action: onAddTransaction)
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(!canAddTransaction)
                    .accessibilityHint(canAddTransaction ? "" : "The list of accounts is not loaded yet.")
            } else if model.isOwner {
                Button("Request withdrawal") { requestModel = model.makeRequestWithdrawalModel() }
                    .buttonStyle(PrimaryButtonStyle())
                    .disabled(!model.canRequestWithdrawal)
            }
        }
        .padding(Theme.Spacing.gutterXl)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private var isFresh: Bool {
        if case .loaded(let rows) = model.recent { return rows.isEmpty }
        return false
    }

    // MARK: Pending

    @ViewBuilder private var pendingSection: some View {
        switch model.pending {
        case .loaded(let requests) where requests.isEmpty:
            EmptyView()
        default:
            VStack(alignment: .leading, spacing: Theme.Spacing.gutterSm) {
                HStack {
                    Text("Pending").textStyle(Theme.Typography.titleMd).foregroundStyle(Theme.onSurface)
                        .accessibilityAddTraits(.isHeader)
                    Spacer()
                    if case .loaded(let requests) = model.pending {
                        Text("\(requests.count) waiting")
                            .textStyle(Theme.Typography.labelSm).foregroundStyle(Theme.onSurfaceVariant)
                    }
                }
                .padding(.horizontal, Theme.Spacing.gutterXs)
                LoadableContent(state: model.pending, errorTitle: "Couldn't load pending requests", retry: model.retry,
                                loading: { SkeletonRows(rows: 1) }, empty: { EmptyView() }) { requests in
                    VStack(spacing: 0) {
                        ForEach(Array(requests.enumerated()), id: \.element.id) { index, request in
                            if index > 0 { Divider().overlay(Theme.outlineVariant) }
                            PendingRow(request: request, model: model)
                        }
                    }
                    .card()
                    .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.lg))
                }
            }
        }
    }

    // MARK: Recent

    private var recentSection: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.gutterSm) {
            Text("Recent").textStyle(Theme.Typography.titleMd).foregroundStyle(Theme.onSurface)
                .padding(.horizontal, Theme.Spacing.gutterXs)
                .accessibilityAddTraits(.isHeader)
            LoadableContent(state: model.recent, isEmpty: { $0.isEmpty },
                            errorTitle: "Couldn't load recent activity", retry: model.retry,
                            loading: { SkeletonRows(rows: 3) },
                            empty: {
                                if onAddTransaction != nil {
                                    EmptyStateView(picture: "EmptyVault", title: "No activity yet",
                                                   message: "Deposits, withdrawals, and monthly interest will appear here once an entry is added.")
                                } else {
                                    EmptyStateView(picture: "EmptyVault", title: "Your account is ready",
                                                   message: "Deposits, withdrawals, and monthly interest will appear here once your banker adds your first deposit.")
                                }
                            }) { rows in
                VStack(spacing: 0) {
                    RecentColumnsHeader()
                    ForEach(rows, id: \.id) { row in
                        Button { selected = row } label: { LedgerRowView(row: row).frame(minHeight: 44).contentShape(Rectangle()) }
                            .buttonStyle(.plain)
                            .accessibilityHint("Shows the details")
                        Divider().overlay(Theme.outlineVariant)
                    }
                    Button(action: onSeeAll) {
                        HStack {
                            Text("See all").textStyle(Theme.Typography.labelLg).foregroundStyle(Theme.gold)
                            Spacer()
                            Image(systemName: "chevron.right").foregroundStyle(Theme.onSurfaceVariant)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, Theme.Spacing.gutterLg)
                        .padding(.vertical, Theme.Spacing.gutterMd)
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("See all transactions")
                }
                .card()
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.lg))
            }
            .sheet(item: $selected) { row in
                EntryDetailView(detail: model.detail(for: row), onClose: { selected = nil },
                                reverse: model.canReverse(row) ? reverse : nil,
                                onReversed: { selected = nil })
                    .macSheetSize(height: 560)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                    .presentationBackground(Theme.surfaceContainer)
                    .presentationCornerRadius(Theme.Radius.xl)
            }
        }
    }
}

// MARK: - Pieces

private struct PendingRow: View {
    let request: WithdrawalRequest
    let model: HomeModel

    @Environment(\.dynamicTypeSize) private var typeSize
    private var isCancelling: Bool { model.cancelling.contains(request.id) }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.gutterSm) {
            let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: Theme.Spacing.gutterSm))
                                                      : AnyLayout(HStackLayout(spacing: Theme.Spacing.gutterMd))
            layout {
                VStack(alignment: .leading, spacing: Theme.Spacing.gutterXs) {
                    Text(request.description).textStyle(Theme.Typography.titleMd).foregroundStyle(EntryTone.asked.color)
                        .lineLimit(2)
                    Text(DisplayText.sentText(createdAt: request.createdAt, now: Date()))
                        .textStyle(Theme.Typography.labelSm).foregroundStyle(Theme.onSurfaceVariant)
                }
                if !typeSize.isAccessibilitySize { Spacer(minLength: Theme.Spacing.gutterSm) }
                MoneyText(request.amount).textStyle(Theme.Typography.titleMd).foregroundStyle(EntryTone.asked.color)
                    .lineLimit(1).minimumScaleFactor(0.5)
                if model.canCancel {
                    Button { Task { await model.cancel(request) } } label: {
                        Group {
                            if isCancelling { ProgressView().controlSize(.small) }
                            else { Image(systemName: "xmark").font(.system(size: 13, weight: .semibold)) }
                        }
                        .foregroundStyle(Theme.onSurfaceVariant)
                        .frame(width: 32, height: 32)
                        .background(Theme.surfaceContainerHigh, in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isCancelling)
                    .accessibilityLabel("Cancel request")
                    .accessibilityHint("\(request.description), \(DisplayText.spoken(request.amount))")
                }
            }
            if model.actionErrorRequestId == request.id, let error = model.actionError {
                Text(error.message)
                    .textStyle(Theme.Typography.labelMd)
                    .foregroundStyle(Theme.softRed)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, Theme.Spacing.gutterLg)
        .padding(.vertical, Theme.Spacing.gutterMd)
        .accessibilityElement(children: .contain)
    }
}

private struct IdentityCard: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let name: String
    let email: String
    let role: Role
    let rateText: String?
    let photoURL: URL?

    var body: some View {
        VStack(spacing: Theme.Spacing.gutterMd) {
            avatar
            VStack(spacing: Theme.Spacing.gutterXs) {
                let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(spacing: Theme.Spacing.gutterSm))
                                                          : AnyLayout(HStackLayout(spacing: Theme.Spacing.gutterSm))
                layout {
                    Text(name).textStyle(Theme.Typography.headlineMd).foregroundStyle(Theme.onSurface)
                    Text(role == .manager ? "Banker" : "Member")
                        .textStyle(Theme.Typography.labelSm)
                        .foregroundStyle(Theme.onSurfaceVariant)
                        .padding(.horizontal, Theme.Spacing.gutterSm)
                        .padding(.vertical, Theme.Spacing.gutterXs)
                        .background(Theme.surfaceContainerHigh, in: Capsule())
                }
                Text(email).textStyle(Theme.Typography.bodyMd).foregroundStyle(Theme.onSurfaceVariant)
                    .lineLimit(1).minimumScaleFactor(0.5)
            }
            .multilineTextAlignment(.center)
            if let rateText {
                Divider().overlay(Theme.outlineVariant)
                Text("Rate: \(rateText)")
                    .textStyle(Theme.Typography.labelSm)
                    .foregroundStyle(Theme.onSurfaceVariant)
                    .monospacedDigit()
            }
        }
        .padding(Theme.Spacing.gutterXl)
        .frame(maxWidth: .infinity)
        .card()
        .accessibilityElement(children: .combine)
    }

    private var avatar: some View {
        AvatarView(name: name, photoURL: photoURL, size: 64, initialsStyle: Theme.Typography.headlineMd,
                   initialsColor: Theme.gold, background: Theme.goldContainer)
        .overlay(Circle().stroke(Theme.outline, lineWidth: 1))
    }
}

private struct SummaryGrid: View {
    let summary: Loadable<HomeModel.Summary>
    /// From the account, not the ledger: shown whatever the history is doing.
    let pending: Cents?
    let retry: () -> Void
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if typeSize.isAccessibilitySize {
            // One tile per row: two columns cannot hold an amount at these sizes.
            VStack(spacing: Theme.Spacing.gutterSm) {
                tile("Total Deposits", .deposits)
                tile("Total Withdrawals", .withdrawals)
                tile("Interest Paid", .interest)
                tile("Pending", .pending)
            }
        } else {
            grid
        }
    }

    private var grid: some View {
        Grid(horizontalSpacing: Theme.Spacing.gutterSm, verticalSpacing: Theme.Spacing.gutterSm) {
            GridRow {
                tile("Total Deposits", .deposits)
                tile("Total Withdrawals", .withdrawals)
            }
            GridRow {
                tile("Interest Paid", .interest)
                tile("Pending", .pending)
            }
        }
    }

    private enum Kind { case deposits, withdrawals, interest, pending }

    private func tile(_ label: String, _ kind: Kind) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.gutterXs) {
            Text(label).textStyle(Theme.Typography.labelSm).foregroundStyle(Theme.onSurfaceVariant)
            value(kind, label)
        }
        .padding(Theme.Spacing.gutterLg)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder private func value(_ kind: Kind, _ label: String) -> some View {
        if kind == .pending {
            if let pending {
                MoneyText(pending).textStyle(Theme.Typography.headlineMd).foregroundStyle(Theme.gold)
                    .lineLimit(1).minimumScaleFactor(0.5)
            } else {
                SkeletonBar(width: 72, height: 24)
            }
        } else {
            ledgerValue(kind)
        }
    }

    @ViewBuilder private func ledgerValue(_ kind: Kind) -> some View {
        switch summary {
        case .loading:
            SkeletonBar(width: 72, height: 24)
        case .failed:
            // An error mark, never $0.00. Tapping it tries again.
            Button(action: retry) {
                Label("Unavailable", systemImage: "exclamationmark.triangle.fill")
                    .labelStyle(.iconOnly)
                    .font(.system(size: 20))
                    .foregroundStyle(Theme.softRed)
                    .frame(minHeight: 28, alignment: .leading)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Couldn't load")
            .accessibilityHint("Tap to try again")
        case .loaded(let s):
            switch kind {
            case .deposits: amount(s.deposits, direction: .credit, color: EntryTone.moneyIn.color)
            case .withdrawals: amount(s.withdrawals, direction: .debit, color: EntryTone.moneyOut.color)
            case .interest: amount(s.interest, direction: .credit, color: EntryTone.interest.color)
            case .pending: EmptyView()   // not a ledger total; see `value`
            }
        }
    }

    @ViewBuilder private func amount(_ cents: Cents, direction: Direction, color: Color) -> some View {
        Group {
            if cents.value == 0 { MoneyText(cents).foregroundStyle(Theme.onSurface) }   // zero has no sign
            else { MoneyText(cents, direction: direction).foregroundStyle(color) }
        }
        .textStyle(Theme.Typography.headlineMd)
        .lineLimit(1)
        .minimumScaleFactor(0.5)
    }
}

#if DEBUG
private struct HomePreview: View {
    @State private var model: HomeModel
    init(_ mode: PreviewBank.Mode, as identity: Identity = PreviewBank.robin) {
        let bank = PreviewBank(mode)
        _model = State(initialValue: HomeModel(identity: identity, accountUid: identity.uid, reads: bank, calls: bank))
    }
    var body: some View { HomeView(model: model).onAppear { model.start() } }
}

#Preview("Active") { HomePreview(.normal) }
#Preview("Empty") { HomePreview(.empty, as: PreviewBank.sam) }
#Preview("Loading") { HomePreview(.loading) }
#Preview("Error") { HomePreview(.failing) }
#endif
