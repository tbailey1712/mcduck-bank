import SwiftUI
import BankCore

/// One customer's account, for the manager (design: manager_customers_detail_mobile). The same Home summary and history a
/// member sees, read for that customer's uid, with "Add transaction" in place of "Request withdrawal" (a manager cannot
/// request or cancel for someone else), and "Reverse" in an entry's detail.
struct CustomerAccountView: View {
    let uid: String
    let identity: Identity
    let customers: CustomersModel
    let calls: BankCalling
    @State private var home: HomeModel
    @State private var transactions: TransactionsModel
    @State private var interestFlag: InterestFlagModel
    @State private var adding: AddTransactionModel?
    @State private var showHistory = false

    init(uid: String, identity: Identity, reads: BankReading, calls: BankCalling, customers: CustomersModel) {
        self.uid = uid
        self.identity = identity
        self.calls = calls
        self.customers = customers
        let models = CustomerAccount.models(identity: identity, uid: uid, reads: reads, calls: calls, reporter: AppReporting.shared)
        _home = State(initialValue: models.home)
        _transactions = State(initialValue: models.transactions)
        _interestFlag = State(initialValue: InterestFlagModel(uid: uid, customers: customers, calls: calls, reporter: AppReporting.shared))
    }

    private var title: String {
        customers.accounts.first { $0.id == uid }.map { $0.displayName.isEmpty ? $0.email : $0.displayName } ?? "Account"
    }

    /// What an entry's detail needs to offer "Reverse"; the same for Home's recent rows and the history.
    private var reverseSupport: ReverseSupport {
        ReverseSupport(
            makeModel: { row in ReverseModel(row: row, calls: calls, accounts: customers.accounts, houseUid: customers.houseUid, reporter: AppReporting.shared) },
            onReversed: { Task { await transactions.refresh() } })
    }

    var body: some View {
        HomeView(model: home, photoURL: customers.accounts.first { $0.id == uid }?.photoURL, onSeeAll: { showHistory = true }, onAddTransaction: openAdd,
                 canAddTransaction: !customers.accounts.isEmpty, accountFooter: AnyView(InterestFlagRow(model: interestFlag)), reverse: reverseSupport)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .navigationTitle(title)
            .navigationDestination(isPresented: $showHistory) {
                TransactionsView(model: transactions, reverse: reverseSupport)
                    #if os(iOS)
                    .navigationBarTitleDisplayMode(.inline)
                    #endif
                    .navigationTitle(title)
                    .onDisappear { transactions.stop() }
            }
            .sheet(item: $adding, onDismiss: { Task { await transactions.refresh() } }) { model in
                AddTransactionView(model: model)
            }
            .onAppear {
                home.start()
                #if DEBUG
                debugOpen()
                #endif
            }
            // Home's listeners stop whenever this screen is covered (they restart on return); the history stops with its own
            // screen, so popping straight to the list leaves nothing registered.
            .onDisappear { home.stop() }
    }

    private func openAdd() {
        guard !customers.accounts.isEmpty else { return }
        #if DEBUG
        let calls: BankCalling = DebugLaunch.arguments.contains("-addTimeoutOnce") ? FirstCreateTimesOut(self.calls) : self.calls
        #endif
        adding = AddTransactionModel(accounts: customers.accounts, uid: uid, houseUid: customers.houseUid, calls: calls, reporter: AppReporting.shared)
    }

    #if DEBUG
    /// Screenshots only: `-openAddTransaction` opens the Add transaction sheet for this customer; `-openHistory` pushes the history;
    /// `-addTimeoutOnce` (read by `openAdd`) makes the sheet's first send time out.
    private func debugOpen() {
        let args = DebugLaunch.arguments
        if args.contains("-openHistory") { showHistory = true }
        if args.contains("-openAddTransaction") {
            Task { try? await Task.sleep(nanoseconds: 800_000_000); if adding == nil { openAdd() } }
        }
    }
    #endif
}

/// What the history screen needs to offer "Reverse" on an entry's detail (managers only; nil for everyone else).
struct ReverseSupport {
    let makeModel: (LedgerRow) -> ReverseModel
    let onReversed: () -> Void
}
