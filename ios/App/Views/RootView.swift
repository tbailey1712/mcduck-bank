import SwiftUI
import BankCore
import FirebaseAuth

/// Switches on the session: sign-in, working, failure, or the signed-in tabs.
struct RootView: View {
    let session: Session
    let offline: OfflineNotice
    let connectivity: ConnectivityWatcher
    let auth: FirebaseAuthClient
    let calls: BankCalling
    let push: PushCoordinator
    @Binding var intro: LaunchIntro
    /// When this window's opening animation began to move; nil until then.
    @State private var introStart: Date?
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    #if DEBUG
    /// Screenshots only (emulator environment): `-standInRole manager|member` shows this screen for Pat or Robin on the
    /// preview doubles, without signing in. For the unsigned Mac build, where Firebase sign-in cannot work.
    private static let standInBank = PreviewBank(.history)
    private static var standInIdentity: Identity? {
        let args = DebugLaunch.arguments
        guard AppEnvironment.current == .emulator, let i = args.firstIndex(of: "-standInRole"), i + 1 < args.count else { return nil }
        return args[i + 1] == "manager" ? PreviewBank.pat : PreviewBank.robin
    }
    #endif

    var body: some View {
        Group {
            #if DEBUG
            if let id = Self.standInIdentity {
                SignedInView(identity: id, reads: Self.standInBank, calls: Self.standInBank, session: PreviewSigningOut(),
                             push: push, offline: offline, photoURL: nil, onSignOut: {})
            } else { realContent }
            #else
            realContent
            #endif
        }
        .background(Theme.surface)
        .preferredColorScheme(.dark)
        #if DEBUG
        // `-offlineNotice` (screenshots only): the line, as when the device has no connection; the real path monitor is ignored.
        .onAppear { if DebugLaunch.arguments.contains("-offlineNotice") { offline.setDeviceOnline(false) } }
        #endif
        .task { await launch() }
        // The opening animation only covers the screen: the launch above, push and everything else run meanwhile.
        .task {
            try? await Task.sleep(for: .seconds(LaunchIntro.handover))
            introStart = .now
            try? await Task.sleep(for: .seconds(LaunchIntro.duration))
            intro.finish()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                // Independent: a slow token refresh or check-in must not hold up push registration.
                Task { await session.refreshRole() }
                Task { await push.retryRegistration() }
            }
        }
        .onChange(of: session.state) { _, state in sessionChanged(state) }
        // The line follows the session: unverified until the bank has answered the check-in.
        .onChange(of: session.isUnverified, initial: true) { _, unverified in offline.setSessionUnverified(unverified) }
        .sheet(isPresented: Binding(get: { push.showsPrePrompt && !holdsLoading }, set: { if !$0 { push.notNow() } })) {
            NotificationPromptView(onAllow: { Task { await push.allow() } }, onNotNow: { push.notNow() })
                .macSheetSize(height: 460)
                .interactiveDismissDisabled()
        }
    }

    @ViewBuilder private var realContent: some View {
        Group {
            switch session.state {
            // One case, so the loading screen that played the opening animation is the one that stays while the session works.
            case _ where holdsLoading, .working:
                WorkingView(playsIntro: holdsLoading)
            case .signedOut, .registrationClosed:
                SignInView(state: session.state, onSignIn: signIn, onTestSignIn: testSignIn)
            case .failed(let error):
                FailureView(error: error, onRetry: retry, onSignOut: signOut)
            case .signedIn(let identity):
                SignedInView(identity: identity, reads: Self.liveReads(FirebaseBankReads(bankId: identity.bankId, reporter: AppReporting.shared)), calls: Self.liveCalls(calls),
                             session: session, push: push, offline: offline, photoURL: Auth.auth().currentUser?.photoURL, onSignOut: signOut)
                    // The generation: a hidden window may never have drawn the sign-out, and its models' listeners ended with it.
                    .id("\(identity.uid)|\(identity.bankId)|\(identity.role.rawValue)|\(session.signInGeneration)")
            }
        }
    }

    /// True while the first loading screen of a cold start must stay up, whatever the session has answered.
    private var holdsLoading: Bool {
        #if DEBUG
        // Test tooling that skips the sign-in also skips the animation.
        if Self.standInIdentity != nil || DebugLaunch.arguments.contains("-testUser") { return false }
        #endif
        return intro.holds(elapsed: introStart.map { Date.now.timeIntervalSince($0) } ?? 0, reduceMotion: reduceMotion)
    }

    /// Registers the device after sign-in. A failed state keeps the device row (its sign-out still removes it);
    /// a finished sign-out, or a launch that ended with nobody signed in, drops a tap that was waiting.
    private func sessionChanged(_ state: Session.State) {
        switch state {
        case .signedIn(let identity):
            watchConnection(signedIn: true)
            Task {
                await push.signedIn(identity)
                #if DEBUG
                simulatePushIfAsked()
                #endif
            }
        case .signedOut, .registrationClosed:
            push.signedOut()
            watchConnection(signedIn: false)
        case .failed:
            push.launchEndedSignedOut()
            watchConnection(signedIn: false)
        case .working:
            break
        }
    }

    private func watchConnection(signedIn: Bool) {
        connectivity.start(signedIn: signedIn)   // the app's one watcher: see McDuckBankApp
    }

    #if DEBUG
    /// `-simulatePush type=withdrawal_request,request_id=abc` (screenshots only): handles that notification as a tap.
    private func simulatePushIfAsked() {
        let args = DebugLaunch.arguments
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
        if DebugLaunch.arguments.contains("-hideTestUsers") { return nil }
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

    /// Screenshots only: `-readsMode loading|fail|empty` (see DebugReads) holds, fails or empties the data reads.
    private static func liveReads(_ reads: BankReading) -> BankReading {
        #if DEBUG
        return DebugReads.wrap(reads)
        #else
        return reads
        #endif
    }

    private static func liveCalls(_ calls: BankCalling) -> BankCalling {
        #if DEBUG
        return HoldingCalls.wrap(calls)
        #else
        return calls
        #endif
    }

    private func launch() async {
        #if DEBUG
        if Self.standInIdentity != nil { return }   // stand-in screens never sign in behind the preview data
        // `-testUser <uid>` (emulator only) signs in as a seeded person, then the normal flow runs.
        let args = DebugLaunch.arguments
        if AppEnvironment.current == .emulator, let i = args.firstIndex(of: "-testUser"), i + 1 < args.count,
           auth.currentUid == nil {
            try? await auth.signInAsTestUser(args[i + 1])
        }
        #endif
        await session.start()
        // A tap that opened the app waits for the sign-in; if there is none, it is dropped.
        if case .signedIn = session.state {} else {
            push.launchEndedSignedOut()
            watchConnection(signedIn: false)   // no state change announces a launch that stays signed out
            await push.retryRegistration()     // the last sign-out's token, if its removal was never confirmed
        }
    }
}

/// The signed-in screen: tabs on the iPhone, a sidebar on the iPad and Mac. Home, Transactions, Profile, Requests, Customers, Activity and Settings are real so far; the other sections are placeholders that later tasks replace one by one.
struct SignedInView: View {
    let identity: Identity
    let photoURL: URL?
    let calls: BankCalling
    let push: PushCoordinator
    let offline: OfflineNotice
    let onSignOut: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    /// Which sending sheets are open (see `SheetGate`): a notification tap waits for them, and so does Sign Out.
    @State private var gate = SheetGate()
    @State private var confirmingSignOut = false
    @State private var columns: NavigationSplitViewVisibility = .all
    @State private var profile: ProfileModel
    @State private var selection: AppSection
    /// The sidebar list's own selection. It follows `selection`, but becomes nil when Back leaves a section in a
    /// collapsed split view (a compact iPad), so choosing the same row again opens it again.
    @State private var sidebarPick: AppSection?
    @Environment(\.horizontalSizeClass) private var sizeClass
    /// Members only: the member's own account. A manager's Home is the bank summary instead.
    @State private var home: HomeModel?
    /// Managers only: the summary of the whole bank (Home), which also supplies the sidebar's rate text.
    @State private var summary: BankSummaryModel?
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
    @State private var testFlightFailed = false
    @Environment(\.openURL) private var openURL
    /// Managers only: the customer a tapped notification names; Customers opens it once its list has it.
    @State private var openCustomer: String?
    private let reads: BankReading

    init(identity: Identity, reads: BankReading, calls: BankCalling, session: SigningOut, push: PushCoordinator,
         offline: OfflineNotice, photoURL: URL?, onSignOut: @escaping () -> Void) {
        self.offline = offline
        self.identity = identity
        self.calls = calls
        self.push = push
        self.photoURL = photoURL
        self.onSignOut = onSignOut
        self.reads = reads
        _home = State(initialValue: identity.role == .member ? HomeModel(identity: identity, accountUid: identity.uid, reads: reads, calls: calls, reporter: AppReporting.shared) : nil)
        _summary = State(initialValue: identity.role == .manager ? BankSummaryModel(identity: identity, reads: reads, reporter: AppReporting.shared) : nil)
        _transactions = State(initialValue: TransactionsModel(identity: identity, accountUid: identity.uid, reads: reads, reporter: AppReporting.shared))
        _requests = State(initialValue: identity.role == .manager ? RequestsModel(identity: identity, reads: reads, calls: Self.requestCalls(calls), reporter: AppReporting.shared) : nil)
        _customers = State(initialValue: identity.role == .manager ? CustomersModel(identity: identity, reads: reads, reporter: AppReporting.shared) : nil)
        _settings = State(initialValue: identity.role == .manager ? SettingsModel(identity: identity, reads: reads, calls: calls, reporter: AppReporting.shared) : nil)
        _activity = State(initialValue: identity.role == .manager ? ActivityModel(reads: Self.activityReads(reads), reporter: AppReporting.shared) : nil)
        _profile = State(initialValue: ProfileModel(identity: identity, reads: reads, session: session,
                                                    notifications: SystemNotificationSystem(), info: .current,
                                                    cleanup: { await push.cleanup() },
                                                    enableNotifications: { await push.turnOn() },
                                                    reporter: AppReporting.shared))
        var first = AppSection.home
        #if DEBUG
        // `-startTab <section>` (screenshots only): open on that tab, for example `-startTab transactions`.
        let args = DebugLaunch.arguments
        if let i = args.firstIndex(of: "-startTab"), i + 1 < args.count, let s = AppSection(rawValue: args[i + 1]),
           AppSection.sections(for: identity.role).contains(s) { first = s }
        #endif
        _selection = State(initialValue: first)
        _sidebarPick = State(initialValue: first)
    }

    /// Screenshots only: `-activityArchiveOnly` makes the new-entries source answer empty, so the log starts at the archive.
    private static func activityReads(_ reads: BankReading) -> BankReading {
        #if DEBUG
        if DebugLaunch.arguments.contains("-activityArchiveOnly") { return NoNewAuditEntries(reads) }
        #endif
        return reads
    }

    /// Screenshots only: `-requestsFailApprove` makes every approve answer `internal` (the call never reaches the server).
    private static func requestCalls(_ calls: BankCalling) -> BankCalling {
        #if DEBUG
        if DebugLaunch.arguments.contains("-requestsFailApprove") { return ApproveFailsInternally(calls) }
        #endif
        return calls
    }

    /// The sidebar on the Mac and the iPad, the tabs on the iPhone (`LayoutRule`). The device decides, never the width, so
    /// the view tree never swaps while the app runs: a Split View resize only reflows the one split view, and an open
    /// sheet, its model and its in-flight send are untouched. Both layouts show `AppSection.sections(for:)` and share
    /// the one `selection`.
    private var usesSidebar: Bool {
        #if os(macOS)
        LayoutRule.usesSidebar(.mac)
        #else
        LayoutRule.usesSidebar(UIDevice.current.userInterfaceIdiom == .pad ? .pad : .phone)
        #endif
    }

    /// Everything that decides whether a tapped notification may be followed now.
    private struct RouteKey: Equatable { let route: PushRoute?; let sheetOpen: Bool }

    private var requestsBadge: Int { requests?.badgeCount ?? 0 }

    var body: some View {
        // The offline line takes real space above the layout (an inset would not reach inside a TabView or a split view and would
        // cover titles and buttons). It is the first child of a stack whose second child is always the layout, so the layout's
        // identity does not change when the line comes or goes: an open sheet, a scroll position and a navigation path survive.
        // While a sending sheet is open the line waits, so nothing moves under a person who is typing or whose send is in flight.
        VStack(spacing: 0) {
            if offline.isShown && gate.mayFollowRoute { OfflineLine(text: offline.text) }
            Group {
                if usesSidebar { sidebarLayout } else { tabLayout }
            }
        }
        .tint(Theme.gold)
        // The connection or the session came back: totals whose last load failed are read again (and only those).
        .onChange(of: offline.recoveries) { _, _ in home?.reloadFailedTotals(); summary?.reloadFailedTotals() }
        .environment(gate)
        // The Mac app-menu Sign Out: offered only with nobody mid-send, and it asks the same question the Profile button asks.
        .focusedSceneValue(\.signOutAction, profile.canSignOut && (settings?.canSignOut ?? true) && gate.mayOfferSignOut ? { confirmingSignOut = true } : nil)
        .confirmationDialog("Sign out of McDuck Bank?", isPresented: $confirmingSignOut, titleVisibility: .visible) {
            Button("Sign out", role: .destructive) { Task { await profile.signOut() } }
            Button("Cancel", role: .cancel) {}
        }
        .onAppear { home?.start(); summary?.start(); requests?.start(); customers?.start() }
        .onDisappear { home?.stop(); summary?.stop(); transactions.stop(); profile.stop(); requests?.stop(); customers?.stop(); settings?.stop(); activity?.stop() }
        // A refreshed identity (a changed name or email) must reach Profile and Settings while they are open.
        .onChange(of: identity) { _, new in profile.updateIdentity(new) }
        // Back from the system's Settings: the notifications row reads the permission again.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                summary?.sceneBecameActive()   // "This month" moves on at the Chicago month boundary
                requests?.refreshCompletedIfStale()   // decisions made on another device
                Task { await profile.refreshNotifications() }
            }
        }
        // A tapped notification: the same tab selection, sheets and customer path the rest of the app uses.
        // While a sending sheet is open the tap is held; it is followed once, after the sheet is closed.
        .task(id: RouteKey(route: push.pendingRoute, sheetOpen: !gate.mayFollowRoute)) { await followPendingRoute() }
        .sheet(item: $pushedEntry) { row in
            EntryDetailView(detail: transactions.detail(for: row), onClose: { pushedEntry = nil })
                .macSheetSize(height: 560)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .presentationBackground(Theme.surfaceContainer)
                .presentationCornerRadius(Theme.Radius.xl)
        }
        .alert("Couldn't open that entry", isPresented: Binding(get: { pushNotice != nil }, set: { if !$0 { pushNotice = nil } })) {
            Button("OK", role: .cancel) {}
        } message: { Text(pushNotice ?? "") }
        .alert("Couldn't open TestFlight", isPresented: $testFlightFailed) {
            Button("OK", role: .cancel) {}
        } message: { Text("Open the TestFlight app to install the update.") }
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
            Sidebar(sections: AppSection.sections(for: identity.role),
                    pick: Binding(get: { sidebarPick }, set: { sidebarPick = $0; if let new = $0 { selection = new } }),
                    selection: selection, name: identity.displayName,
                    role: identity.role, requestsBadge: requestsBadge, rateText: home?.rateText ?? summary?.rateText)
                .navigationSplitViewColumnWidth(min: 220, ideal: 240, max: 280)
        } detail: {
            content(for: selection)
                .background(Theme.surface)
        }
        .navigationSplitViewStyle(.balanced)
        .onChange(of: selection) { _, new in sidebarPick = new }
        // After Back at compact width the pick is nil (the section list). Make it agree with the shown section again when the
        // width becomes regular and when a sending sheet opens, so a collapse never drops the detail that hosts an open sheet.
        .onChange(of: sizeClass) { _, new in if new == .regular { sidebarPick = selection } }
        .onChange(of: gate.mayFollowRoute) { _, mayFollow in if !mayFollow { sidebarPick = selection } }
        #if DEBUG
        // Screenshots only: `-forceCompact`, `-flipCompactAfter` and `-compactControlFile` change the size class (DebugCompact).
        .task {
            #if canImport(UIKit)
            await DebugCompact.runIfAsked()
            #endif
        }
        // Screenshots only: `-collapseSidebar` starts with the sidebar hidden; `-toggleSidebarAfter <seconds>` hides it (and with
        // `-restoreSidebar` shows it again), so a sheet that is open meanwhile can be seen to survive the columns being rearranged.
        .task {
            let args = DebugLaunch.arguments
            if args.contains("-collapseSidebar") { try? await Task.sleep(nanoseconds: 1_000_000_000); columns = .detailOnly }
            if let i = args.firstIndex(of: "-toggleSidebarAfter"), i + 1 < args.count, let s = Double(args[i + 1]) {
                try? await Task.sleep(nanoseconds: UInt64(s * 1_000_000_000))
                columns = .detailOnly
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                if args.contains("-restoreSidebar") { columns = .all }
            }
        }
        #endif
    }

    private func followPendingRoute() async {
        guard let route = push.routeToFollow(gate: gate) else { return }
        let destination = await PushDestination.resolve(route, identity: identity, reads: reads)
        guard !Task.isCancelled, gate.mayFollowRoute else { return }
        push.consumeRoute()
        switch destination {
        case nil: break
        case .tab(let section)?: selection = section
        case .entry(let row)?:
            selection = PushDestination.entrySection(for: identity.role)
            pushedEntry = row
        case .customer(let uid)?:
            selection = .customers
            openCustomer = uid
        case .entryUnavailable(let fallback, let error)?:
            selection = fallback
            pushNotice = ErrorStateView.message(for: error)
        case .testFlight(let url)?:
            // The selected tab does not change. If the system does not take the address, say what to do instead.
            openURL(url) { accepted in if !accepted { testFlightFailed = true } }
            return
        }
        if destination != nil { sidebarPick = selection }     // in a collapsed split view this also shows the section the route chose
    }

    @ViewBuilder private func content(for section: AppSection) -> some View {
        switch section {
        case .home:
            if let summary { BankSummaryView(model: summary, onOpenRequests: { selection = .requests }) }
            else if let home { HomeView(model: home, photoURL: photoURL, onSeeAll: { selection = .transactions }) }
        case .transactions:
            TransactionsView(model: transactions)
        case .profile:
            ProfileView(model: profile, photoURL: photoURL)
        case .requests:
            if let requests { RequestsView(model: requests, reads: reads) } else { PlaceholderSectionView(section: section) }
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
    func accountsListed(onChange: @escaping (Loadable<Listed<Account>>) -> Void) -> Listening { inner.accountsListed(onChange: onChange) }
    func requestsListed(uid: String, status: RequestStatus, onChange: @escaping (Loadable<Listed<WithdrawalRequest>>) -> Void) -> Listening {
        inner.requestsListed(uid: uid, status: status, onChange: onChange)
    }
    func pendingRequestsListed(onChange: @escaping (Loadable<Listed<WithdrawalRequest>>) -> Void) -> Listening { inner.pendingRequestsListed(onChange: onChange) }
    func pendingRateChangesListed(onChange: @escaping (Loadable<Listed<RateChange>>) -> Void) -> Listening { inner.pendingRateChangesListed(onChange: onChange) }
    func recentRows(uid: String, limit: Int, onChange: @escaping (Loadable<[LedgerRow]>) -> Void) -> Listening {
        inner.recentRows(uid: uid, limit: limit, onChange: onChange)
    }
    func rowsPage(uid: String, after: LedgerCursor?, limit: Int) async throws -> LedgerPage { try await inner.rowsPage(uid: uid, after: after, limit: limit) }
    func recentAllRows(limit: Int, onChange: @escaping (Loadable<[LedgerRow]>) -> Void) -> Listening { inner.recentAllRows(limit: limit, onChange: onChange) }
    func allRowsPage(after: LedgerCursor?, limit: Int) async throws -> LedgerPage { try await inner.allRowsPage(after: after, limit: limit) }
    func rows(uid: String, transferId: String) async throws -> [LedgerRow] { try await inner.rows(uid: uid, transferId: transferId) }
    func decidedRequestsPage(after: RequestCursor?, limit: Int) async throws -> RequestPage { try await inner.decidedRequestsPage(after: after, limit: limit) }
    func auditPage(archive: Bool, after: AuditCursor?, limit: Int) async throws -> AuditPage {
        archive ? try await inner.auditPage(archive: true, after: after, limit: limit) : AuditPage(entries: [], next: nil)
    }
}
#endif
