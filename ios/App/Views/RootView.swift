import SwiftUI
import BankCore
import FirebaseAuth

/// Switches on the session: sign-in, working, failure, or the signed-in tabs.
struct RootView: View {
    let session: Session
    let auth: FirebaseAuthClient
    let calls: BankCalling
    let push: PushCoordinator
    @Environment(\.scenePhase) private var scenePhase

    #if DEBUG
    /// Screenshots only (emulator environment): `-standInRole manager|member` shows this screen for Pat or Robin on the
    /// preview doubles, without signing in. For the unsigned Mac build, where Firebase sign-in cannot work.
    private static var standInIdentity: Identity? {
        let args = ProcessInfo.processInfo.arguments
        guard AppEnvironment.current == .emulator, let i = args.firstIndex(of: "-standInRole"), i + 1 < args.count else { return nil }
        return args[i + 1] == "manager" ? PreviewBank.pat : PreviewBank.robin
    }
    #endif

    var body: some View {
        Group {
            #if DEBUG
            if let id = Self.standInIdentity {
                SignedInView(identity: id, reads: PreviewBank(.history), calls: PreviewBank(.history), session: PreviewSigningOut(),
                             push: push, photoURL: nil, onSignOut: {})
            } else { realContent }
            #else
            realContent
            #endif
        }
        .background(Theme.surface)
        .preferredColorScheme(.dark)
        .task { await launch() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { Task { await session.refreshRole(); await push.retryRegistration() } }
        }
        .onChange(of: session.state) { _, state in sessionChanged(state) }
        .sheet(isPresented: Binding(get: { push.showsPrePrompt }, set: { if !$0 { push.notNow() } })) {
            NotificationPromptView(onAllow: { Task { await push.allow() } }, onNotNow: { push.notNow() })
                .interactiveDismissDisabled()
        }
    }

    @ViewBuilder private var realContent: some View {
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
                             session: session, push: push, photoURL: Auth.auth().currentUser?.photoURL, onSignOut: signOut)
                    .id("\(identity.uid)|\(identity.bankId)|\(identity.role.rawValue)")
            }
        }
    }

    /// Registers the device after sign-in. A failed state keeps the device row (its sign-out still removes it);
    /// a finished sign-out, or a launch that ended with nobody signed in, drops a tap that was waiting.
    private func sessionChanged(_ state: Session.State) {
        switch state {
        case .signedIn(let identity):
            Task {
                await push.signedIn(identity)
                #if DEBUG
                simulatePushIfAsked()
                #endif
            }
        case .signedOut, .registrationClosed:
            push.signedOut()
        case .failed:
            push.launchEndedSignedOut()
        case .working:
            break
        }
    }

    #if DEBUG
    /// `-simulatePush type=withdrawal_request,request_id=abc` (screenshots only): handles that notification as a tap.
    private func simulatePushIfAsked() {
        let args = ProcessInfo.processInfo.arguments
        guard AppEnvironment.current == .emulator, let i = args.firstIndex(of: "-simulatePush"), i + 1 < args.count else { return }
        var data: [String: String] = [:]
        for pair in args[i + 1].split(separator: ",") {
            let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
            if kv.count == 2 { data[kv[0]] = kv[1] }
        }
        push.received(tap: data)
    }
    #endif

    private func signIn() { Task { await session.signIn() } }
    /// The device row goes first, while still signed in; the session bounds how long that may take and signs out after it either way.
    private func signOut() { Task { await session.signOut(before: { await push.cleanup() }) } }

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
        // A tap that opened the app waits for the sign-in; if there is none, it is dropped.
        if case .signedIn = session.state {} else { push.launchEndedSignedOut() }
    }
}

/// The tabs. Home, Transactions, Profile, Requests, Customers, Activity and Settings are real so far; the other sections are placeholders that later tasks replace one by one.
struct SignedInView: View {
    let identity: Identity
    let photoURL: URL?
    let calls: BankCalling
    let push: PushCoordinator
    let onSignOut: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var columns: NavigationSplitViewVisibility = .all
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
    /// A tapped notification's entry, shown in a sheet.
    @State private var pushedEntry: LedgerRow?
    /// A tapped notification whose entry could not be read: said in plain words, never "not found".
    @State private var pushNotice: String?
    /// Managers only: the customer a tapped notification names; Customers opens it once its list has it.
    @State private var openCustomer: String?
    private let reads: BankReading

    init(identity: Identity, reads: BankReading, calls: BankCalling, session: SigningOut, push: PushCoordinator,
         photoURL: URL?, onSignOut: @escaping () -> Void) {
        self.identity = identity
        self.calls = calls
        self.push = push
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
                                                    notifications: SystemNotificationSystem(), info: .current,
                                                    cleanup: { await push.cleanup() },
                                                    enableNotifications: { await push.turnOn() }))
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

    /// The sidebar on the Mac and at regular width (iPad, also split view when wide); the tabs at compact width.
    /// Both show `AppSection.sections(for:)`, and both use the one `selection`, so a size change keeps the section.
    private var usesSidebar: Bool {
        #if os(macOS)
        true
        #else
        sizeClass == .regular
        #endif
    }

    private var requestsBadge: Int { requests?.badgeCount ?? 0 }

    var body: some View {
        Group {
            if usesSidebar { sidebarLayout } else { tabLayout }
        }
        .tint(Theme.gold)
        .focusedSceneValue(\.signOutAction, profile.canSignOut ? { Task { await profile.signOut() } } : nil)
        .onAppear { home.start(); requests?.start(); customers?.start() }
        .onDisappear { home.stop(); transactions.stop(); profile.stop(); requests?.stop(); customers?.stop(); settings?.stop(); activity?.stop() }
        // A refreshed identity (a changed name or email) must reach Profile and Settings while they are open.
        .onChange(of: identity) { _, new in profile.updateIdentity(new) }
        // Back from the system's Settings: the notifications row reads the permission again.
        .onChange(of: scenePhase) { _, phase in if phase == .active { Task { await profile.refreshNotifications() } } }
        // A tapped notification: the same tab selection, sheets and customer path the rest of the app uses.
        .task(id: push.pendingRoute) { await followPendingRoute() }
        .sheet(item: $pushedEntry) { row in
            EntryDetailView(detail: transactions.detail(for: row), onClose: { pushedEntry = nil })
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationBackground(Theme.surfaceContainer)
                .presentationCornerRadius(Theme.Radius.xl)
        }
        .alert("Couldn't open that entry", isPresented: Binding(get: { pushNotice != nil }, set: { if !$0 { pushNotice = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(pushNotice ?? "") }
    }

    private var tabLayout: some View {
        TabView(selection: $selection) {
            ForEach(AppSection.sections(for: identity.role), id: \.self) { section in
                content(for: section)
                    .badge(section == .requests ? requestsBadge : 0)
                    .tabItem { Label(section.title, systemImage: section.symbol) }
                    .tag(section)
            }
        }
    }

    private var sidebarLayout: some View {
        NavigationSplitView(columnVisibility: $columns) {
            Sidebar(sections: AppSection.sections(for: identity.role), selection: $selection, name: identity.displayName,
                    role: identity.role, requestsBadge: requestsBadge, rateText: home.rateText)
                .navigationSplitViewColumnWidth(min: 220, ideal: 240, max: 280)
        } detail: {
            content(for: selection)
                .background(Theme.surface)
                #if os(iOS)
                .toolbar(.hidden, for: .navigationBar)
                #endif
        }
        .navigationSplitViewStyle(.balanced)
    }

    private func followPendingRoute() async {
        guard let route = push.pendingRoute else { return }
        let destination = await PushDestination.resolve(route, identity: identity, reads: reads)
        guard !Task.isCancelled else { return }
        push.consumeRoute()
        switch destination {
        case nil: break
        case .tab(let section)?: selection = section
        case .entry(let row)?:
            selection = identity.role == .manager ? .home : .transactions
            pushedEntry = row
        case .customer(let uid)?:
            selection = .customers
            openCustomer = uid
        case .entryUnavailable(let fallback, let error)?:
            selection = fallback
            pushNotice = ErrorStateView.message(for: error)
        }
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
            if let customers { CustomersView(model: customers, identity: identity, reads: reads, calls: calls, openUid: $openCustomer) }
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
