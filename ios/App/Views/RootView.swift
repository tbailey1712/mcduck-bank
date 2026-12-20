import SwiftUI
import BankCore
import FirebaseAuth

/// Switches on the session: sign-in, working, failure, or the signed-in tabs.
struct RootView: View {
    let session: Session
    let auth: FirebaseAuthClient
    let calls: BankCalling
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            switch session.state {
            case .signedOut, .registrationClosed:
                SignInView(state: session.state, onSignIn: signIn, onTestSignIn: testSignIn)
            case .working:
                WorkingView()
            case .failed(let error):
                FailureView(error: error, onRetry: retry, onSignOut: signOut)
            case .signedIn(let identity):
                SignedInView(identity: identity, reads: FirebaseBankReads(bankId: identity.bankId), calls: calls,
                             session: session, photoURL: Auth.auth().currentUser?.photoURL, onSignOut: signOut)
                    .id("\(identity.uid)|\(identity.bankId)|\(identity.role.rawValue)")
            }
        }
        .background(Theme.surface)
        .preferredColorScheme(.dark)
        .task { await launch() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await session.refreshRole() } }
        }
    }

    private func signIn() { Task { await session.signIn() } }
    private func signOut() { Task { await session.signOut(before: {}) } }

    /// After a failure: with a person still signed in, run the session steps again (this also finishes a sign-out that
    /// did not complete); with nobody signed in there is nothing to resume, so start a new sign-in.
    private func retry() {
        Task {
            if auth.currentUid == nil { await session.signIn() } else { await session.start() }
        }
    }

    private var testSignIn: ((String) -> Void)? {
        #if DEBUG
        guard AppEnvironment.current == .emulator else { return nil }
        // `-hideTestUsers` (screenshots only): show the sign-in screen as a release build does.
        if ProcessInfo.processInfo.arguments.contains("-hideTestUsers") { return nil }
        return { uid in
            Task {
                do { try await auth.signInAsTestUser(uid) } catch { return }
                await session.start()
            }
        }
        #else
        return nil
        #endif
    }

    private func launch() async {
        #if DEBUG
        // `-testUser <uid>` (emulator only) signs in as a seeded person, then the normal flow runs.
        let args = ProcessInfo.processInfo.arguments
        if AppEnvironment.current == .emulator, let i = args.firstIndex(of: "-testUser"), i + 1 < args.count,
           auth.currentUid == nil {
            try? await auth.signInAsTestUser(args[i + 1])
        }
        #endif
        await session.start()
    }
}

/// The tabs. Home, Transactions, Profile, Requests, Customers, Activity and Settings are real so far; the other sections are placeholders that later tasks replace one by one.
struct SignedInView: View {
    let identity: Identity
    let photoURL: URL?
    let calls: BankCalling
    let onSignOut: () -> Void
    @State private var profile: ProfileModel
    @State private var selection: AppSection
    @State private var home: HomeModel
    @State private var transactions: TransactionsModel
    /// Managers only: the queue's listeners also feed the tab's badge, so it runs while any tab is showing.
    @State private var requests: RequestsModel?
    /// Managers only: the accounts (and who has requests waiting) for the Customers tab and its sheets.
    @State private var customers: CustomersModel?
    /// Managers only: Settings (interest, registration, statements).
    @State private var settings: SettingsModel?
    /// Managers only: the audit log, as plain sentences.
    @State private var activity: ActivityModel?
    private let reads: BankReading

    init(identity: Identity, reads: BankReading, calls: BankCalling, session: SigningOut, photoURL: URL?, onSignOut: @escaping () -> Void) {
        self.identity = identity
        self.calls = calls
        self.photoURL = photoURL
        self.onSignOut = onSignOut
        self.reads = reads
        _home = State(initialValue: HomeModel(identity: identity, accountUid: identity.uid, reads: reads, calls: calls))
        _transactions = State(initialValue: TransactionsModel(identity: identity, accountUid: identity.uid, reads: reads))
        _requests = State(initialValue: identity.role == .manager ? RequestsModel(identity: identity, reads: reads, calls: Self.requestCalls(calls)) : nil)
        _customers = State(initialValue: identity.role == .manager ? CustomersModel(identity: identity, reads: reads) : nil)
        _settings = State(initialValue: identity.role == .manager ? SettingsModel(identity: identity, reads: reads, calls: calls) : nil)
        _activity = State(initialValue: identity.role == .manager ? ActivityModel(reads: Self.activityReads(reads)) : nil)
        _profile = State(initialValue: ProfileModel(identity: identity, reads: reads, session: session,
                                                    notifications: PlaceholderNotificationStatus(), info: .current))
        var first = AppSection.home
        #if DEBUG
        // `-startTab <section>` (screenshots only): open on that tab, for example `-startTab transactions`.
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-startTab"), i + 1 < args.count, let s = AppSection(rawValue: args[i + 1]),
           AppSection.sections(for: identity.role).contains(s) { first = s }
        #endif
        _selection = State(initialValue: first)
    }

    /// Screenshots only: `-activityArchiveOnly` makes the new-entries source answer empty, so the log starts at the archive.
    private static func activityReads(_ reads: BankReading) -> BankReading {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-activityArchiveOnly") { return NoNewAuditEntries(reads) }
        #endif
        return reads
    }

    /// Screenshots only: `-requestsFailApprove` makes every approve answer `internal` (the call never reaches the server).
    private static func requestCalls(_ calls: BankCalling) -> BankCalling {
        #if DEBUG
        if ProcessInfo.processInfo.arguments.contains("-requestsFailApprove") { return ApproveFailsInternally(calls) }
        #endif
        return calls
    }

    var body: some View {
        TabView(selection: $selection) {
            ForEach(AppSection.sections(for: identity.role), id: \.self) { section in
                content(for: section)
                    .badge(section == .requests ? (requests?.badgeCount ?? 0) : 0)
                    .tabItem { Label(section.title, systemImage: section.symbol) }
                    .tag(section)
            }
        }
        .tint(Theme.gold)
        .onAppear { home.start(); requests?.start(); customers?.start() }
        .onDisappear { home.stop(); transactions.stop(); profile.stop(); requests?.stop(); customers?.stop(); settings?.stop(); activity?.stop() }
        // A refreshed identity (a changed name or email) must reach Profile and Settings while they are open.
        .onChange(of: identity) { _, new in profile.updateIdentity(new) }
    }

    @ViewBuilder private func content(for section: AppSection) -> some View {
        switch section {
        case .home:
            HomeView(model: home, photoURL: photoURL, onSeeAll: { selection = .transactions })
        case .transactions:
            TransactionsView(model: transactions)
        case .profile:
            ProfileView(model: profile, photoURL: photoURL)
        case .requests:
            if let requests { RequestsView(model: requests) } else { PlaceholderSectionView(section: section) }
        case .customers:
            if let customers { CustomersView(model: customers, identity: identity, reads: reads, calls: calls) }
            else { PlaceholderSectionView(section: section) }
        case .activity:
            if let activity { ActivityView(model: activity) } else { PlaceholderSectionView(section: section) }
        case .settings:
            if let settings { SettingsView(model: settings, profile: profile, photoURL: photoURL, onOpenRequests: { selection = .requests }) }
            else { PlaceholderSectionView(section: section) }
        default:
            PlaceholderSectionView(section: section)
        }
    }
}

#if DEBUG
/// Screenshots only: forwards everything, but the new-entries audit source is empty.
private struct NoNewAuditEntries: BankReading {
    let inner: BankReading
    init(_ inner: BankReading) { self.inner = inner }
    func account(uid: String, onChange: @escaping (Loadable<Account>) -> Void) -> Listening { inner.account(uid: uid, onChange: onChange) }
    func accounts(onChange: @escaping (Loadable<[Account]>) -> Void) -> Listening { inner.accounts(onChange: onChange) }
    func bank(onChange: @escaping (Loadable<Bank>) -> Void) -> Listening { inner.bank(onChange: onChange) }
    func settings(onChange: @escaping (Loadable<BankSettings>) -> Void) -> Listening { inner.settings(onChange: onChange) }
    func requests(uid: String, status: RequestStatus, onChange: @escaping (Loadable<[WithdrawalRequest]>) -> Void) -> Listening {
        inner.requests(uid: uid, status: status, onChange: onChange)
    }
    func pendingRequests(onChange: @escaping (Loadable<[WithdrawalRequest]>) -> Void) -> Listening { inner.pendingRequests(onChange: onChange) }
    func pendingRateChanges(onChange: @escaping (Loadable<[RateChange]>) -> Void) -> Listening { inner.pendingRateChanges(onChange: onChange) }
    func recentRows(uid: String, limit: Int, onChange: @escaping (Loadable<[LedgerRow]>) -> Void) -> Listening {
        inner.recentRows(uid: uid, limit: limit, onChange: onChange)
    }
    func rowsPage(uid: String, after: LedgerCursor?, limit: Int) async throws -> LedgerPage { try await inner.rowsPage(uid: uid, after: after, limit: limit) }
    func rows(uid: String, transferId: String) async throws -> [LedgerRow] { try await inner.rows(uid: uid, transferId: transferId) }
    func auditPage(archive: Bool, after: AuditCursor?, limit: Int) async throws -> AuditPage {
        archive ? try await inner.auditPage(archive: true, after: after, limit: limit) : AuditPage(entries: [], next: nil)
    }
}
#endif
