import XCTest
import Darwin
import Security
import FirebaseCore
import FirebaseAuth
import FirebaseFirestore
import BankCore
@testable import McDuckBank

/// Tests against the seeded Firebase emulators (project demo-mcduck, bank bank-1).
/// Run them with `ios/scripts/with-emulators.sh ios/scripts/test-app.sh`. When the emulator ports are
/// not reachable every test here skips itself (XCTSkip), so a plain `test-app.sh` still passes.
///
/// Seed (server/functions/test/e2e/seed-app.js): manager-1 (Pat, house account, balance 0), member-1 (Robin,
/// balance 100000, one pending request of 2000 "Birthday gift", rows Opening deposit / Interest / Allowance),
/// member-2 (Sam, balance 5000), member-3 (Jo, 70 ledger rows: 69 back-dated entries and one reversal), rate 2.00, premium -2.14, benchmark 4.14, registration closed, one pending
/// rate change to 2.25. Tests that change data use their own amounts and keys and assert on deltas, and
/// leave member-1 exactly as seeded.
final class EmulatorTests: XCTestCase {
    private var auth: FirebaseAuthClient!
    private var calls: FirebaseBankCalls!
    private var reads: FirebaseBankReads!
    private var listeners: [Listening] = []

    static func reachable(port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let result = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        return result == 0
    }

    /// Firebase Auth stores its user in the data-protection keychain. A Mac app signed ad hoc (no team) gets
    /// errSecMissingEntitlement (-34018) there, so sign-in cannot work on this Mac host; simulators have no such limit.
    static func keychainUsable() -> Bool {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.mcducklabs.mcduckbank.keychain-probe",
            kSecAttrAccount as String: "probe",
            kSecValueData as String: Data([0]),
            kSecUseDataProtectionKeychain as String: true,
        ]
        let status = SecItemAdd(query as CFDictionary, nil)
        if status == errSecSuccess || status == errSecDuplicateItem {
            var del = query
            del[kSecValueData as String] = nil
            SecItemDelete(del as CFDictionary)
            return true
        }
        return false
    }

    override func setUpWithError() throws {
        // Under with-emulators.sh a test that cannot run is a failure, never a skip, so a harness run cannot go
        // green with nothing executed. (The Mac host cannot sign in at all; see keychainUsable.)
        let required = ProcessInfo.processInfo.environment["REQUIRE_EMULATORS"] == "1"
        let reachable = [9099, 8181, 5001].allSatisfy(Self.reachable(port:))
        let isEmulator = AppEnvironment.current == .emulator
        let keychain = Self.keychainUsable()
        if required, !(reachable && isEmulator && keychain) {
            #if os(macOS)
            throw XCTSkip("Mac host: Firebase Auth has no keychain without a signing team; emulator tests run on the iPhone simulator.")
            #else
            XCTFail("REQUIRE_EMULATORS is set but the emulator tests cannot run (ports reachable: \(reachable), emulator environment: \(isEmulator), keychain: \(keychain))")
            throw XCTSkip("cannot run")
            #endif
        }
        try XCTSkipUnless(reachable, "Emulators are not running; use ios/scripts/with-emulators.sh")
        try XCTSkipUnless(isEmulator, "Needs -environment emulator")
        try XCTSkipUnless(keychain,
                          "Firebase Auth needs the data-protection keychain; this ad-hoc signed host has none (it needs a signing team). Runs on the simulator.")
        if FirebaseApp.app() == nil { McDuckBankApp.configureFirebase(for: .emulator) }
        auth = FirebaseAuthClient()
        calls = FirebaseBankCalls()
        reads = FirebaseBankReads(bankId: "bank-1")
    }

    override func tearDown() {
        listeners.forEach { $0.stop() }
        listeners = []
        if auth != nil { try? auth.signOut() }
    }

    // MARK: helpers

    @discardableResult
    private func signIn(_ uid: String) async throws -> (bankId: String?, role: String?, displayName: String, email: String) {
        try await auth.signInAsTestUser(uid)
        XCTAssertEqual(auth.currentUid, uid)
        _ = try await calls.createAccount(signIn: true)
        return try await auth.refreshClaims()
    }

    private func signOutNow() throws { try auth.signOut(); XCTAssertNil(auth.currentUid) }

    /// Collects what a listener delivers; callbacks arrive on the main thread.
    final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Loadable<T> = .loading
        private(set) var onMainThread = true
        var latest: Loadable<T> { lock.lock(); defer { lock.unlock() }; return value }
        func set(_ v: Loadable<T>) { lock.lock(); value = v; if !Thread.isMainThread { onMainThread = false }; lock.unlock() }
    }

    private func waitUntil<T>(_ box: Box<T>, timeout: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line,
                              _ ok: (Loadable<T>) -> Bool) async -> Loadable<T> {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if ok(box.latest) { return box.latest }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("Timed out; last value \(box.latest)", file: file, line: line)
        return box.latest
    }

    private func watch<T>(_ start: (@escaping (Loadable<T>) -> Void) -> Listening) -> Box<T> {
        let box = Box<T>()
        listeners.append(start { box.set($0) })
        return box
    }

    private func account(_ uid: String, where ok: @escaping (Account) -> Bool = { _ in true }) async -> Account? {
        let box = watch { self.reads.account(uid: uid, onChange: $0) }
        if case .loaded(let a) = await waitUntil(box, { if case .loaded(let a) = $0 { return ok(a) } else { return false } }) { return a }
        return nil
    }

    // MARK: the first emulator tests

    func test_memberSignsInAndReadsOwnAccount() async throws {
        let claims = try await signIn("member-1")
        XCTAssertEqual(claims.bankId, "bank-1")
        XCTAssertEqual(claims.role, "member")
        XCTAssertEqual(claims.displayName, "Robin")
        let a = await account("member-1")
        XCTAssertEqual(a?.balance, Cents(value: 100_000))
        XCTAssertEqual(a?.held, Cents(value: 2_000))
        XCTAssertEqual(a?.available, Cents(value: 98_000))
        XCTAssertEqual(a?.displayName, "Robin")
    }

    func test_memberCannotListAccounts() async throws {
        try await signIn("member-1")
        let box = watch { self.reads.accounts(onChange: $0) }
        let result = await waitUntil(box) { if case .loading = $0 { return false } else { return true } }
        guard case .failed(let error) = result else { return XCTFail("Expected a failure, got \(result)") }
        guard case .refused = error else { return XCTFail("Expected .refused, got \(error)") }
        XCTAssertTrue(box.onMainThread)
    }

    func test_createThenCancelRequest() async throws {
        try await signIn("member-1")
        let pending = watch { self.reads.requests(uid: "member-1", status: .pending, onChange: $0) }
        _ = await waitUntil(pending) { if case .loaded(let r) = $0 { return r.count == 1 } else { return false } }
        let key = OperationKey.new()
        let id = try await calls.createWithdrawalRequest(key: key, amount: Cents(value: 700), description: "Cancel me")
        XCTAssertEqual(id, key.value)
        let withNew = await waitUntil(pending) { if case .loaded(let r) = $0 { return r.contains { $0.id == id } } else { return false } }
        guard case .loaded(let rows) = withNew, let mine = rows.first(where: { $0.id == id }) else { return XCTFail("Request not listed") }
        XCTAssertEqual(mine.amount, Cents(value: 700))
        XCTAssertEqual(mine.status, .pending)
        XCTAssertEqual(rows.count, 2)
        let heldUp = await account("member-1") { $0.held == Cents(value: 2_700) }
        XCTAssertEqual(heldUp?.held, Cents(value: 2_700))

        try await calls.cancelWithdrawalRequest(key: .new(), requestId: id)
        let gone = await waitUntil(pending) { if case .loaded(let r) = $0 { return !r.contains { $0.id == id } } else { return false } }
        guard case .loaded(let after) = gone else { return XCTFail("Not loaded") }
        XCTAssertEqual(after.count, 1)
        XCTAssertEqual(after.first?.description, "Birthday gift")
        let heldBack = await account("member-1") { $0.held == Cents(value: 2_000) }
        XCTAssertEqual(heldBack?.held, Cents(value: 2_000))
    }

    func test_sameKeyTwice_makesOneRequest() async throws {
        try await signIn("member-1")
        let key = OperationKey.new()
        let first = try await calls.createWithdrawalRequest(key: key, amount: Cents(value: 300), description: "Twice")
        let second = try await calls.createWithdrawalRequest(key: key, amount: Cents(value: 300), description: "Twice")
        XCTAssertEqual(first, second)
        let pending = watch { self.reads.requests(uid: "member-1", status: .pending, onChange: $0) }
        let result = await waitUntil(pending) { if case .loaded(let r) = $0 { return r.contains { $0.id == first } } else { return false } }
        guard case .loaded(let rows) = result else { return XCTFail("Not loaded") }
        XCTAssertEqual(rows.filter { $0.id == first }.count, 1)
        XCTAssertEqual(rows.count, 2)
        let a = await account("member-1") { $0.held == Cents(value: 2_300) }
        XCTAssertEqual(a?.held, Cents(value: 2_300), "held rose once, not twice")
        try await calls.cancelWithdrawalRequest(key: .new(), requestId: first)
        let back = await account("member-1") { $0.held == Cents(value: 2_000) }
        XCTAssertEqual(back?.held, Cents(value: 2_000))
    }

    func test_aCallableThatDoesNotExist_isReportedOnceByTheAdapter() async throws {
        try await signIn("member-1")
        let rec = AppRecordingReporter()
        let probing = FirebaseBankCalls(reporter: rec)
        for _ in 0..<2 {
            do { _ = try await probing.send("noSuchCallableForReportingProbe", nil); XCTFail("Should have failed") } catch is BankError {}
        }
        XCTAssertEqual(rec.count, 1, "reported once (and only once): \(rec.messages)")
        XCTAssertTrue(rec.messages.first?.hasPrefix("calls/noSuchCallableForReportingProbe com.firebase.functions ") == true, "\(rec.messages)")
    }

    func test_notEnoughBalance_showsServerMessage() async throws {
        try await signIn("member-2")
        do {
            _ = try await calls.createWithdrawalRequest(key: .new(), amount: Cents(value: 900_000), description: "Too much")
            XCTFail("Should have been refused")
        } catch let error as BankError {
            XCTAssertEqual(error, .refused("Not enough available balance."))
            XCTAssertEqual(error.message, "Not enough available balance.")
        }
    }

    func test_managerApproves_memberBalanceDrops() async throws {
        try await signIn("member-2")
        let id = try await calls.createWithdrawalRequest(key: .new(), amount: Cents(value: 123), description: "Approve me")
        try signOutNow()

        let claims = try await signIn("manager-1")
        XCTAssertEqual(claims.role, "manager")
        let before = await account("member-2") { $0.held.value >= 123 }
        let houseBefore = await account("manager-1")
        guard let b = before, let h = houseBefore else { return XCTFail("Accounts not loaded") }
        let queue = watch { self.reads.pendingRequests(onChange: $0) }
        _ = await waitUntil(queue) { if case .loaded(let r) = $0 { return r.contains { $0.id == id } } else { return false } }

        let transferId = try await calls.approveWithdrawalRequest(key: .new(), requestId: id)
        XCTAssertFalse(transferId.isEmpty)
        let after = await account("member-2") { $0.balance == Cents(value: b.balance.value - 123) }
        XCTAssertEqual(after?.balance, Cents(value: b.balance.value - 123))
        XCTAssertEqual(after?.held, Cents(value: b.held.value - 123))
        let houseAfter = await account("manager-1") { $0.balance == Cents(value: h.balance.value + 123) }
        XCTAssertEqual(houseAfter?.balance, Cents(value: h.balance.value + 123))
        _ = await waitUntil(queue) { if case .loaded(let r) = $0 { return !r.contains { $0.id == id } } else { return false } }
        let rows = try await reads.rows(uid: "member-2", transferId: transferId)
        XCTAssertEqual(rows.first?.amount, Cents(value: 123))
    }

    // MARK: completed requests, undo and cancel

    /// Every decided request the manager can read, a page at a time.
    private func allDecided(limit: Int) async throws -> [WithdrawalRequest] {
        var cursor: RequestCursor?
        var all: [WithdrawalRequest] = []
        var pages = 0
        repeat {
            let page = try await reads.decidedRequestsPage(after: cursor, limit: limit)
            XCTAssertEqual(page.skipped, 0)
            all += page.requests
            cursor = page.next
            pages += 1
        } while cursor != nil && pages < 50
        XCTAssertNil(cursor)
        return all
    }

    func test_decidedRequestsPage_newestChangeFirst_pagesWithoutDuplicates() async throws {
        try await signIn("member-2")
        var mine: [String] = []
        for cents in [31, 32, 33] {
            mine.append(try await calls.createWithdrawalRequest(key: .new(), amount: Cents(value: cents), description: "Page \(cents)"))
        }
        try signOutNow()
        try await signIn("manager-1")
        for id in mine {   // rejected one after the other, so the last one rejected changed last
            try await calls.rejectWithdrawalRequest(key: .new(), requestId: id, reason: "Paging test")
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        let first = try await reads.decidedRequestsPage(after: nil, limit: 2)
        XCTAssertEqual(first.requests.count, 2)
        XCTAssertNotNil(first.next, "a full page may be followed by more")
        XCTAssertEqual(first.requests.map(\.id), [mine[2], mine[1]], "the most recently changed first")

        let all = try await allDecided(limit: 2)
        XCTAssertEqual(Set(all.map(\.id)).count, all.count, "no request appears on two pages")
        XCTAssertEqual(all.map(\.updatedAt), all.map(\.updatedAt).sorted(by: >), "updated_at descending across pages")
        XCTAssertTrue(all.allSatisfy { [.approved, .rejected, .cancelled].contains($0.status) })
        let order = all.map(\.id).filter(mine.contains)
        XCTAssertEqual(order, [mine[2], mine[1], mine[0]])
        let rejected = try XCTUnwrap(all.first { $0.id == mine[0] })
        XCTAssertEqual(rejected.status, .rejected)
        XCTAssertEqual(rejected.reason, "Paging test")
        XCTAssertNotNil(rejected.decidedAt)
        XCTAssertEqual(rejected.decidedBy, "manager-1")
        XCTAssertFalse(all.contains { $0.id == "seed-request-member-1-0001" }, "a waiting request is not completed")
    }

    func test_managerReopensApprovedRequest_backToWaitingAndHeld() async throws {
        try await signIn("member-2")
        let id = try await calls.createWithdrawalRequest(key: .new(), amount: Cents(value: 141), description: "Reopen me")
        try signOutNow()
        try await signIn("manager-1")
        let queue = watch { self.reads.pendingRequests(onChange: $0) }
        _ = await waitUntil(queue) { if case .loaded(let r) = $0 { return r.contains { $0.id == id } } else { return false } }
        let held = await account("member-2") { $0.held.value >= 141 }
        let houseBefore = await account("manager-1")
        guard let before = held, let house = houseBefore else { return XCTFail("Accounts not loaded") }

        _ = try await calls.approveWithdrawalRequest(key: .new(), requestId: id)
        let approved = await account("member-2") { $0.balance == Cents(value: before.balance.value - 141) }
        XCTAssertEqual(approved?.held, Cents(value: before.held.value - 141))
        let decided = try await allDecided(limit: 10)
        let done = try XCTUnwrap(decided.first { $0.id == id })
        XCTAssertEqual(done.status, .approved)
        XCTAssertNotNil(done.transferId)

        try await calls.reopenWithdrawalRequest(key: .new(), requestId: id, reason: "Approved by mistake")
        let back = await account("member-2") { $0.balance == before.balance && $0.held == before.held }
        XCTAssertEqual(back?.balance, before.balance, "the withdrawal was reversed")
        XCTAssertEqual(back?.held, before.held, "and the amount is held again")
        let houseBack = await account("manager-1") { $0.balance == house.balance }
        XCTAssertEqual(houseBack?.balance, house.balance)
        let result = await waitUntil(queue) { if case .loaded(let r) = $0 { return r.contains { $0.id == id && $0.status == .pending } } else { return false } }
        guard case .loaded(let waiting) = result, let again = waiting.first(where: { $0.id == id }) else { return XCTFail("Not waiting again") }
        XCTAssertEqual(again.status, .pending)
        XCTAssertNil(again.decidedAt)
        XCTAssertNil(again.decidedBy)
        XCTAssertNil(again.transferId)
        let after = try await allDecided(limit: 10)
        XCTAssertFalse(after.contains { $0.id == id }, "no longer completed")

        try await calls.rejectWithdrawalRequest(key: .new(), requestId: id, reason: nil)   // leave nothing waiting
    }

    func test_oneRequest_approve_reopen_approveAgain_cancel() async throws {
        try await signIn("member-2")
        let id = try await calls.createWithdrawalRequest(key: .new(), amount: Cents(value: 161), description: "Chain")
        try signOutNow()
        try await signIn("manager-1")
        let start = await account("member-2") { $0.held.value >= 161 }
        guard let before = start else { return XCTFail("Account not loaded") }
        let queue = watch { self.reads.pendingRequests(onChange: $0) }

        _ = try await calls.approveWithdrawalRequest(key: .new(), requestId: id)
        _ = await account("member-2") { $0.balance == Cents(value: before.balance.value - 161) }

        // A blank reason is refused (invalid-argument) and changes nothing.
        do {
            try await calls.reopenWithdrawalRequest(key: .new(), requestId: id, reason: "   ")
            XCTFail("Expected a refusal for a blank reason")
        } catch let error as BankError {
            guard case .refused(let message) = error else { return XCTFail("Expected .refused, got \(error)") }
            XCTAssertFalse(message.isEmpty)
        }
        let stillApproved = try await allDecided(limit: 10)
        XCTAssertEqual(stillApproved.first { $0.id == id }?.status, .approved)

        try await calls.reopenWithdrawalRequest(key: .new(), requestId: id, reason: "Approved by mistake")
        let reopened = await account("member-2") { $0.balance == before.balance && $0.held == before.held }
        XCTAssertEqual(reopened?.held, before.held, "pending and held again")
        _ = await waitUntil(queue) { if case .loaded(let r) = $0 { return r.contains { $0.id == id && $0.status == .pending } } else { return false } }

        _ = try await calls.approveWithdrawalRequest(key: .new(), requestId: id)
        _ = await account("member-2") { $0.balance == Cents(value: before.balance.value - 161) }
        try await calls.cancelDecidedWithdrawalRequest(key: .new(), requestId: id, reason: "Not allowed")
        let end = await account("member-2") { $0.balance == before.balance }
        XCTAssertEqual(end?.balance, before.balance)
        XCTAssertEqual(end?.held, Cents(value: before.held.value - 161), "a cancelled request holds nothing")
        let decided = try await allDecided(limit: 10)
        let done = try XCTUnwrap(decided.first { $0.id == id })
        XCTAssertEqual(done.status, .cancelled)
        XCTAssertNotNil(done.reversedByTransferId)
    }

    func test_managerCancelsApprovedRequest_cancelledAndBalanceRestored() async throws {
        try await signIn("member-2")
        let id = try await calls.createWithdrawalRequest(key: .new(), amount: Cents(value: 151), description: "Cancel me later")
        try signOutNow()
        try await signIn("manager-1")
        let held = await account("member-2") { $0.held.value >= 151 }
        let houseBefore = await account("manager-1")
        guard let before = held, let house = houseBefore else { return XCTFail("Accounts not loaded") }

        _ = try await calls.approveWithdrawalRequest(key: .new(), requestId: id)
        _ = await account("member-2") { $0.balance == Cents(value: before.balance.value - 151) }

        try await calls.cancelDecidedWithdrawalRequest(key: .new(), requestId: id, reason: "Not allowed")
        let after = await account("member-2") { $0.balance == before.balance }
        XCTAssertEqual(after?.balance, before.balance, "the withdrawal was reversed")
        XCTAssertEqual(after?.held, Cents(value: before.held.value - 151), "a cancelled request holds nothing")
        let houseAfter = await account("manager-1") { $0.balance == house.balance }
        XCTAssertEqual(houseAfter?.balance, house.balance)
        let decided = try await allDecided(limit: 10)
        let done = try XCTUnwrap(decided.first { $0.id == id })
        XCTAssertEqual(done.status, .cancelled)
        XCTAssertNotNil(done.reversedByTransferId)
        XCTAssertEqual(done.reason, "Not allowed")
        // the request is cancelled, so cancelling again is refused with the server's sentence
        do {
            try await calls.cancelDecidedWithdrawalRequest(key: .new(), requestId: id, reason: "Again")
            XCTFail("Expected a refusal")
        } catch let error as BankError {
            XCTAssertEqual(error.message, "This request is not approved.")
        }
    }

    func test_recentRows_newestFirst_andPaging() async throws {
        try await signIn("member-1")
        let box = watch { self.reads.recentRows(uid: "member-1", limit: 10, onChange: $0) }
        let result = await waitUntil(box) { if case .loaded(let r) = $0 { return r.count >= 3 } else { return false } }
        guard case .loaded(let recent) = result else { return XCTFail("Not loaded") }
        XCTAssertEqual(recent.prefix(3).map(\.description), ["Allowance", "Interest", "Opening deposit"])
        XCTAssertTrue(recent[0].timestamp >= recent[1].timestamp && recent[1].timestamp >= recent[2].timestamp)

        let page1 = try await reads.rowsPage(uid: "member-1", after: nil, limit: 2)
        XCTAssertEqual(page1.rows.map(\.description), ["Allowance", "Interest"])
        let cursor = try XCTUnwrap(page1.next)
        let page2 = try await reads.rowsPage(uid: "member-1", after: cursor, limit: 2)
        XCTAssertEqual(page2.rows.map(\.description), ["Opening deposit"])
        XCTAssertNil(page2.next)
    }

    func test_member3_pagesThroughWholeHistory() async throws {
        try await signIn("member-3")
        var cursor: LedgerCursor?
        var ids: [String] = []
        var sizes: [Int] = []
        var timestamps: [Date] = []
        repeat {
            let page = try await reads.rowsPage(uid: "member-3", after: cursor, limit: 30)
            XCTAssertEqual(page.skipped, 0)
            sizes.append(page.rows.count)
            ids += page.rows.map(\.id)
            timestamps += page.rows.map(\.timestamp)
            cursor = page.next
        } while cursor != nil && sizes.count < 10
        XCTAssertNil(cursor, "the last page has no cursor")
        XCTAssertEqual(sizes, [30, 30, 10])
        XCTAssertEqual(ids.count, 70, "the seed makes 69 entries and one reversal for member-3")
        XCTAssertEqual(Set(ids).count, ids.count, "no row appears on two pages")
        XCTAssertEqual(timestamps, timestamps.sorted(by: >), "newest first across pages")
    }

    func test_allRows_newestFirst_acrossEveryAccount_andPaging() async throws {
        try await signIn("manager-1")   // only a manager may read every account's rows
        let box = watch { self.reads.recentAllRows(limit: 5, onChange: $0) }
        let result = await waitUntil(box) { if case .loaded(let r) = $0 { return r.count >= 20 } else { return false } }
        guard case .loaded(let recent) = result else { return XCTFail("Not loaded") }
        XCTAssertEqual(recent.count, 20, "limit 5 fetches 4 times as many, so five remain after the house's rows are dropped")
        XCTAssertEqual(recent.map(\.timestamp), recent.map(\.timestamp).sorted(by: >), "newest first")

        var cursor: LedgerCursor?
        var ids: [String] = []
        var timestamps: [Date] = []
        var owners = Set<String>()
        var pages = 0
        repeat {
            let page = try await reads.allRowsPage(after: cursor, limit: 30)
            XCTAssertEqual(page.skipped, 0)
            ids += page.rows.map(\.id)
            timestamps += page.rows.map(\.timestamp)
            owners.formUnion(page.rows.map(\.userId))
            cursor = page.next
            pages += 1
        } while cursor != nil && pages < 20
        XCTAssertNil(cursor, "the last page has no cursor")
        XCTAssertGreaterThanOrEqual(pages, 3, "member-3 alone has 70 rows")
        XCTAssertGreaterThanOrEqual(ids.count, 70 + 3)
        XCTAssertEqual(Set(ids).count, ids.count, "no row appears on two pages")
        XCTAssertEqual(timestamps, timestamps.sorted(by: >), "newest first across pages")
        XCTAssertTrue(["member-1", "member-2", "member-3"].allSatisfy(owners.contains), "rows of every account")
    }

    func test_rowsByTransferId() async throws {
        try await signIn("member-1")
        let page = try await reads.rowsPage(uid: "member-1", after: nil, limit: 3)
        let target = try XCTUnwrap(page.rows.last)
        let rows = try await reads.rows(uid: "member-1", transferId: target.transferId)
        XCTAssertEqual(rows.map(\.id), [target.id])
        XCTAssertEqual(rows.first?.description, "Opening deposit")
        let none = try await reads.rows(uid: "member-1", transferId: "no-such-transfer")
        XCTAssertTrue(none.isEmpty)
    }

    func test_newUser_registrationClosed() async throws {
        try await auth.signInAsTestUser("newcomer-1")
        // The emulator gives a brand-new Google identity a uid of its own.
        let uid = try XCTUnwrap(auth.currentUid)
        XCTAssertFalse(["manager-1", "member-1", "member-2"].contains(uid))
        do {
            _ = try await calls.createAccount(signIn: true)
            XCTFail("Registration is closed")
        } catch let error as BankError {
            XCTAssertEqual(error, .registrationClosed)
        }
    }

    func test_pendingRateChange_isListed() async throws {
        try await signIn("member-1")
        let box = watch { self.reads.pendingRateChanges(onChange: $0) }
        let result = await waitUntil(box) { if case .loaded(let r) = $0 { return !r.isEmpty } else { return false } }
        guard case .loaded(let changes) = result, let change = changes.first else { return XCTFail("Not loaded") }
        XCTAssertEqual(changes.count, 1)
        XCTAssertEqual(change.status, .pending)
        XCTAssertEqual(change.currentPercent, Decimal(string: "2.00"))
        XCTAssertEqual(change.proposedPercent, Decimal(string: "2.25"))
        XCTAssertEqual(change.benchmarkPercent, Decimal(string: "4.14"))
        XCTAssertEqual(change.premiumPercent, Decimal(string: "-1.89"))
    }

    /// Member-2 (Sam) is used because other tests assert on member-1's seeded state; the other member-2 tests
    /// assert on deltas and Sam has no seeded request, so `held` starts at zero. 111 cents is far below
    /// the 5000 balance and is cancelled again, so the amounts the other tests see are unchanged afterwards.
    @MainActor
    func test_member2_requestFromModel_appearsInPendingAndHolds() async throws {
        try await signIn("member-2")
        let loaded = await account("member-2")
        let before = try XCTUnwrap(loaded)
        let pending = watch { self.reads.requests(uid: "member-2", status: .pending, onChange: $0) }
        _ = await waitUntil(pending) { if case .loaded = $0 { return true } else { return false } }

        let model = RequestWithdrawalModel(available: before.available, calls: calls, locale: Locale(identifier: "en_US"))
        model.amountText = "1.11"
        model.description = "  Model test request  "
        XCTAssertEqual(model.validation, .ok)
        await model.send()
        XCTAssertEqual(model.state, .sent)
        // Everything after the send is asserted without an early return, and the cancel at the end always runs, so a
        // failing assertion cannot leave a hold on member-2. (Teardown blocks run after tearDown() has signed out.)
        let sentId = model.sentRequestId
        XCTAssertNotNil(sentId)

        let listed = await waitUntil(pending) { if case .loaded(let r) = $0 { return r.contains { $0.id == sentId } } else { return false } }
        if case .loaded(let rows) = listed {
            let mine = rows.first { $0.id == sentId }
            XCTAssertEqual(mine?.amount, Cents(value: 111))
            XCTAssertEqual(mine?.description, "Model test request")
            XCTAssertEqual(mine?.status, .pending)
        }
        let held = await account("member-2") { $0.held.value == before.held.value + 111 }
        XCTAssertEqual(held?.held, Cents(value: before.held.value + 111), "held rose by exactly the amount")
        XCTAssertEqual(held?.balance, before.balance, "no money moved")

        if let sentId {
            try await calls.cancelWithdrawalRequest(key: .new(), requestId: sentId)
            let gone = await waitUntil(pending) { if case .loaded(let r) = $0 { return !r.contains { $0.id == sentId } } else { return false } }
            if case .loaded = gone {} else { XCTFail("Not loaded") }
        }
        let back = await account("member-2") { $0.held == before.held }
        XCTAssertEqual(back?.held, before.held, "cancelling released the hold")
    }

    // MARK: manager Requests (RequestsModel with the real adapters)

    private let manager = Identity.preview(uid: "manager-1", role: .manager, displayName: "Pat", email: "pat@example.com")

    /// Waits for a condition on the model's list (polling; the model is main-actor and the listeners are on main).
    @MainActor
    private func waitForItems(_ model: RequestsModel, timeout: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line,
                              _ ok: ([RequestsModel.Item]) -> Bool) async -> [RequestsModel.Item]? {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if case .loaded(let items) = model.items, ok(items) { return items }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("Timed out; last list \(model.items)", file: file, line: line)
        return nil
    }

    /// Sam asks for `cents`, then Pat's session runs `body` with the request id. Whatever `body` does (or fails to do), the
    /// request is rejected afterwards if it is still pending, so a failing assertion cannot leave a hold on member-2.
    @MainActor
    private func asManagerWithSamsRequest(cents: Int, description: String, _ body: (String) async throws -> Void) async throws {
        try await signIn("member-2")
        let id = try await calls.createWithdrawalRequest(key: .new(), amount: Cents(value: cents), description: description)
        // From here on the request exists and holds Sam's money: every path, including a failed sign-in, ends in a rejection
        // attempt as Pat (refused, harmlessly, when the request was already decided).
        func cleanUp() async {
            if auth.currentUid != "manager-1" {
                try? auth.signOut()
                try? await auth.signInAsTestUser("manager-1")
            }
            do { try await calls.rejectWithdrawalRequest(key: .new(), requestId: id, reason: nil) }
            catch let e as BankError { if case .refused = e {} else { XCTFail("cleanup could not reject \(id): \(e)") } }
            catch { XCTFail("cleanup could not reject \(id): \(error)") }
        }
        do {
            try signOutNow()
            try await signIn("manager-1")
            try await body(id)
        } catch {
            await cleanUp()
            throw error
        }
        await cleanUp()
    }

    /// Read-only: the seeded pending request for Robin and the seeded rate change both appear. Neither is decided here
    /// (other tests assert on them).
    @MainActor
    func test_manager_requestsModel_listsSeededRequestAndRateChange() async throws {
        try await signIn("manager-1")
        let model = RequestsModel(identity: manager, reads: reads, calls: calls)
        model.start()
        defer { model.stop() }
        let items = await waitForItems(model) { items in
            items.contains { if case .withdrawal(let r, _) = $0 { return r.userId == "member-1" && r.description == "Birthday gift" } else { return false } }
                && items.contains { if case .rateChange = $0 { return true } else { return false } }
        }
        guard let items else { return }
        let withdrawals = items.compactMap { item -> (WithdrawalRequest, Account?)? in
            if case .withdrawal(let r, let o) = item { return (r, o) } else { return nil }
        }
        let robins = withdrawals.filter { $0.0.userId == "member-1" && $0.0.description == "Birthday gift" }
        XCTAssertEqual(robins.count, 1)
        XCTAssertEqual(robins.first?.0.amount, Cents(value: 2_000))
        XCTAssertEqual(robins.first?.1?.displayName, "Robin", "the owner comes from the accounts listener")
        let change = items.compactMap { item -> RateChange? in if case .rateChange(let c) = item { return c } else { return nil } }
        XCTAssertEqual(change.count, 1)
        XCTAssertEqual(RequestsModel.figures(try XCTUnwrap(change.first)),
                       RequestsModel.RateFigures(fedRate: "4.14%", fedFundsPremium: "-1.89%", currentRate: "2.00%", proposedRate: "2.25%"))
        if case .rateChange = items.first {} else { XCTFail("rate changes are listed first") }
        XCTAssertGreaterThanOrEqual(model.badgeCount, 2)
    }

    /// Sam's own amounts (137 cents; Sam has no seeded request); other member-2 tests assert on deltas, and this one leaves
    /// the balance lower by exactly the amount it approved.
    @MainActor
    func test_manager_approvesThroughModel_balanceFalls_heldReturns_itemLeaves() async throws {
        try await signIn("member-2")
        let startAccount = await account("member-2")
        let start = try XCTUnwrap(startAccount)
        try signOutNow()
        try await asManagerWithSamsRequest(cents: 137, description: "Approve through model") { id in
            let model = RequestsModel(identity: manager, reads: reads, calls: calls)
            model.start()
            defer { model.stop() }
            let items = await waitForItems(model) { $0.contains { $0.id == id } }
            guard let item = items?.first(where: { $0.id == id }), case .withdrawal(let request, let owner) = item else { return XCTFail("request not listed") }
            XCTAssertEqual(owner?.displayName, "Sam")
            XCTAssertEqual(request.amount, Cents(value: 137))
            let held = await account("member-2") { $0.held.value == start.held.value + 137 }
            XCTAssertEqual(held?.held, Cents(value: start.held.value + 137))

            await model.approve(request)
            XCTAssertNil(model.errors[id])
            let after = await account("member-2") { $0.balance.value == start.balance.value - 137 && $0.held == start.held }
            XCTAssertEqual(after?.balance, Cents(value: start.balance.value - 137), "balance fell by exactly the amount")
            XCTAssertEqual(after?.held, start.held, "the hold was released")
            _ = await waitForItems(model) { !$0.contains { $0.id == id } }
            XCTAssertNil(model.decision(for: id), "forgotten once the listener removed the item")
            await model.approve(request)      // nothing left to decide
            XCTAssertNil(model.errors[id])
        }
    }

    @MainActor
    func test_manager_rejectsThroughModel_withNote_balanceUnchanged_heldReturns() async throws {
        try await signIn("member-2")
        let startAccount = await account("member-2")
        let start = try XCTUnwrap(startAccount)
        try signOutNow()
        try await asManagerWithSamsRequest(cents: 211, description: "Reject through model") { id in
            let model = RequestsModel(identity: manager, reads: reads, calls: calls)
            model.start()
            defer { model.stop() }
            let items = await waitForItems(model) { $0.contains { $0.id == id } }
            guard let item = items?.first(where: { $0.id == id }), case .withdrawal(let request, _) = item else { return XCTFail("request not listed") }
            let held = await account("member-2") { $0.held.value == start.held.value + 211 }
            XCTAssertEqual(held?.held, Cents(value: start.held.value + 211))

            await model.reject(request, reason: "  Not this time  ")
            XCTAssertNil(model.errors[id])
            let after = await account("member-2") { $0.held == start.held }
            XCTAssertEqual(after?.held, start.held, "the hold was released")
            XCTAssertEqual(after?.balance, start.balance, "no money moved")
            _ = await waitForItems(model) { !$0.contains { $0.id == id } }
            let rejected = watch { self.reads.requests(uid: "member-2", status: .rejected, onChange: $0) }
            let result = await waitUntil(rejected) { if case .loaded(let r) = $0 { return r.contains { $0.id == id } } else { return false } }
            if case .loaded(let rows) = result { XCTAssertEqual(rows.first { $0.id == id }?.reason, "Not this time", "trimmed note") }
        }
    }

    // MARK: manager Add transaction and Reverse (the models with the real adapters)

    private let us = Locale(identifier: "en_US")

    @MainActor
    private func managerAccounts() async -> [Account] {
        let box = watch { self.reads.accounts(onChange: $0) }
        let result = await waitUntil(box) { if case .loaded = $0 { return true } else { return false } }
        if case .loaded(let all) = result { return all }
        return []
    }

    private func newestRows(_ uid: String) async throws -> [LedgerRow] {
        try await reads.rowsPage(uid: uid, after: nil, limit: 100).rows
    }

    /// Reverses whatever the test posted that is still standing, so a failing assertion (or a throw) cannot leave
    /// member-2's balance changed. A refusal (already reversed, or never posted) is fine here.
    private func cleanUp(transfers: [String]) async {
        for t in transfers { _ = try? await calls.reverseTransaction(key: .new(), transferId: t, reason: "Test cleanup") }
    }

    /// Posts a deposit of `amount` into member-2 through the Add transaction model and returns the row it made.
    @MainActor
    private func depositIntoSam(_ amount: String, description: String, date: String? = nil) async throws -> (model: AddTransactionModel, row: LedgerRow?) {
        let everyone = await managerAccounts()
        let model = AddTransactionModel(accounts: everyone, uid: "member-2", houseUid: "manager-1", calls: calls, locale: us)
        model.amountText = amount
        model.description = description
        if let date { model.businessDate = date }
        model.review()
        XCTAssertEqual(model.step, .confirm)
        await model.send()
        let rows = try await newestRows("member-2")
        return (model, rows.first { $0.description == description })
    }

    /// A deposit of its own distinctive amount (12.34) dated today: the balance rises by exactly that and one new row appears
    /// with today's Central business date.
    @MainActor
    func test_manager_addTransactionModel_depositsIntoMember2_dated_today() async throws {
        try await signIn("manager-1")
        let beforeAccount = await account("member-2")
        let before = try XCTUnwrap(beforeAccount)
        let rowsBefore = try await newestRows("member-2")
        var posted: [String] = []
        do {
            let (model, row) = try await depositIntoSam("12.34", description: "Task 12 deposit today")
            if let t = row?.transferId { posted.append(t) }
            XCTAssertEqual(model.step, .sent)
            XCTAssertEqual(model.sentBalanceAfter, Cents(value: before.balance.value + 1_234))
            XCTAssertEqual(model.successSentence, "Deposited $12.34 into Sam's account.")
            let after = await account("member-2") { $0.balance.value == before.balance.value + 1_234 }
            XCTAssertEqual(after?.balance, Cents(value: before.balance.value + 1_234), "the balance rose by exactly the amount")
            XCTAssertEqual(after?.held, before.held)
            let rowsAfter = try await newestRows("member-2")
            XCTAssertEqual(rowsAfter.count, rowsBefore.count + 1, "exactly one new ledger row")
            XCTAssertEqual(row?.amount, Cents(value: 1_234))
            XCTAssertEqual(row?.direction, .credit)
            XCTAssertEqual(row?.type, .deposit)
            XCTAssertEqual(row?.businessDate, CentralDate.today(now: Date()))
            XCTAssertEqual(row?.balanceAfter, Cents(value: before.balance.value + 1_234))
        } catch {
            await cleanUp(transfers: posted)
            throw error
        }
        await cleanUp(transfers: posted)
    }

    /// A back-dated deposit lands under the date that was chosen, not today's.
    @MainActor
    func test_manager_addTransactionModel_backDatedDeposit_landsUnderThatBusinessDate() async throws {
        try await signIn("manager-1")
        let beforeAccount = await account("member-2")
        let before = try XCTUnwrap(beforeAccount)
        var posted: [String] = []
        do {
            let (model, row) = try await depositIntoSam("23.45", description: "Task 12 deposit back-dated", date: "2026-11-15")
            if let t = row?.transferId { posted.append(t) }
            XCTAssertEqual(model.step, .sent)
            XCTAssertEqual(row?.businessDate, "2026-11-15")
            XCTAssertNotEqual(row?.businessDate, CentralDate.today(now: Date()))
            XCTAssertEqual(row?.amount, Cents(value: 2_345))
            let after = await account("member-2") { $0.balance.value == before.balance.value + 2_345 }
            XCTAssertEqual(after?.balance, Cents(value: before.balance.value + 2_345))
            // A future date never reaches the server: the model blocks it.
            let everyone = await managerAccounts()
            let blocked = AddTransactionModel(accounts: everyone, uid: "member-2", calls: calls, locale: us)
            blocked.amountText = "1.00"
            blocked.businessDate = "2999-01-01"
            XCTAssertFalse(blocked.canReview)
        } catch {
            await cleanUp(transfers: posted)
            throw error
        }
        await cleanUp(transfers: posted)
    }

    /// Reverses its own 34.56 deposit with a reason: the balance returns, the original row shows reversed, a reversal row
    /// carries the reason; a second attempt (from a stale copy of the row) is refused with the server's words.
    @MainActor
    func test_manager_reverseModel_reversesDeposit_thenASecondAttemptIsRefused() async throws {
        try await signIn("manager-1")
        let beforeAccount = await account("member-2")
        let before = try XCTUnwrap(beforeAccount)
        var posted: [String] = []
        do {
            let (_, original) = try await depositIntoSam("34.56", description: "Task 12 deposit to reverse")
            let row = try XCTUnwrap(original)
            posted.append(row.transferId)
            _ = await account("member-2") { $0.balance.value == before.balance.value + 3_456 }

            let everyone = await managerAccounts()
            let reverse = ReverseModel(row: row, calls: calls, accounts: everyone, houseUid: "manager-1")
            XCTAssertFalse(reverse.canSend, "no reason yet")
            reverse.reason = "  Entered by mistake \n"
            XCTAssertTrue(reverse.canSend)
            let negative = await reverse.send()
            XCTAssertEqual(reverse.state, .sent)
            XCTAssertEqual(negative, [], "member-2 is not below zero")
            XCTAssertEqual(reverse.negativeNotes, [])
            let back = await account("member-2") { $0.balance == before.balance }
            XCTAssertEqual(back?.balance, before.balance, "the balance returned")

            let rows = try await newestRows("member-2")
            let originalNow = rows.first { $0.id == row.id }
            XCTAssertNotNil(originalNow?.reversedBy, "the original row shows as reversed")
            let reversal = rows.first { $0.reverses == row.id }
            XCTAssertEqual(reversal?.type, .reversal)
            XCTAssertEqual(reversal?.description, "Entered by mistake", "the reason, trimmed")
            XCTAssertEqual(reversal?.id, originalNow?.reversedBy)
            XCTAssertEqual(reversal?.direction, .debit)
            XCTAssertEqual(reversal?.amount, Cents(value: 3_456))
            XCTAssertFalse(ReverseModel.isReversible(try XCTUnwrap(originalNow)))
            XCTAssertFalse(ReverseModel.isReversible(try XCTUnwrap(reversal)))

            let second = ReverseModel(row: row, calls: calls, accounts: everyone, houseUid: "manager-1")   // stale copy
            second.reason = "Again"
            XCTAssertTrue(second.canSend, "the stale row still looks reversible")
            let none = await second.send()
            XCTAssertEqual(none, [])
            XCTAssertEqual(second.failureMessage, "This entry has already been reversed.")
            XCTAssertFalse(second.needsDismissWarning, "a definite refusal")
            let still = await account("member-2")
            XCTAssertEqual(still?.balance, before.balance, "nothing moved")
            let reversalRows = try await newestRows("member-2").filter { $0.reverses == row.id }
            XCTAssertEqual(reversalRows.count, 1, "still one reversal")
        } catch {
            await cleanUp(transfers: posted)
            throw error
        }
        await cleanUp(transfers: posted)
    }

    /// A withdrawal far above what member-2 has is not blocked by the form; the server refuses it in its own words and
    /// nothing changes anywhere.
    @MainActor
    func test_manager_addTransactionModel_withdrawalAboveAvailable_isRefusedByTheServer_nothingChanges() async throws {
        try await signIn("manager-1")
        let beforeAccount = await account("member-2")
        let before = try XCTUnwrap(beforeAccount)
        let houseAccount = await account("manager-1")
        let house = try XCTUnwrap(houseAccount)
        let rowsBefore = try await newestRows("member-2")
        let houseRowsBefore = try await newestRows("manager-1")
        let everyone = await managerAccounts()
        let model = AddTransactionModel(accounts: everyone, uid: "member-2", houseUid: "manager-1", calls: calls, locale: us)
        model.type = .withdrawal
        model.amountText = "99999.00"
        model.description = "Task 12 too much"
        XCTAssertNotNil(model.advisory, "the form only says it may be refused")
        XCTAssertTrue(model.canReview)
        model.review()
        await model.send()
        XCTAssertEqual(model.step, .failed(.refused("Not enough available balance.")))
        XCTAssertEqual(model.failureMessage, "Not enough available balance.")
        XCTAssertFalse(model.needsDismissWarning)
        let after = await account("member-2")
        XCTAssertEqual(after?.balance, before.balance)
        XCTAssertEqual(after?.held, before.held)
        let rowsAfter = try await newestRows("member-2")
        let houseRowsAfter = try await newestRows("manager-1")
        XCTAssertEqual(rowsAfter.count, rowsBefore.count, "no row was added")
        XCTAssertEqual(houseRowsAfter.count, houseRowsBefore.count, "the house account saw nothing")
        let houseAfter = await account("manager-1")
        XCTAssertEqual(houseAfter?.balance, house.balance)
    }

    // MARK: Settings (Task 13)

    /// Polls a condition on the model (main actor) until it holds.
    @MainActor
    private func waitFor(_ what: String, timeout: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line,
                         _ ok: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if ok() { return true }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("Timed out waiting for \(what)", file: file, line: line)
        return false
    }

    /// Settings as Pat, all four listeners loaded. The locale is fixed so the premium text does not depend on the simulator.
    @MainActor
    private func loadedSettings() async -> SettingsModel? {
        let model = SettingsModel(identity: manager, reads: reads, calls: calls, locale: Locale(identifier: "en_US"))
        model.start()
        let ok = await waitFor("the settings listeners") {
            if case .loaded = model.interest, case .loaded = model.accounts { return true } else { return false }
        }
        if !ok { model.stop(); return nil }
        return model
    }

    /// Proposing the premium already in force is `noChange` on the real server. The server also supersedes the pending
    /// rate change (it returns to the rate in force), so the seeded change is gone afterwards; the same premium it carried
    /// (-1.89) is proposed again at the end on every path, which makes an identical pending change (new id, same figures)
    /// that the other tests read. Nothing else is proposed.
    @MainActor
    func test_manager_settingsModel_noChange_thenTheSeededProposalIsRestored() async throws {
        try await signIn("manager-1")
        guard let model = await loadedSettings() else { return }
        defer { model.stop() }
        do {
            XCTAssertEqual(model.rateBreakdown?.rateText, "2.00%")
            XCTAssertEqual(model.rateBreakdown?.fedRateText, "4.14%")
            XCTAssertEqual(model.rateBreakdown?.premiumText, "-2.14%")
            XCTAssertEqual(model.premiumText, "-2.14", "the field starts as the premium in force")
            _ = await waitFor("the seeded pending change") { model.pendingChange != nil }
            XCTAssertEqual(model.pendingChangeText, "A change to 2.25% is waiting for approval in Requests.")
            let outcome = await model.proposePremium()
            XCTAssertEqual(outcome, .noChange)
            XCTAssertEqual(model.premiumResultText, "Nothing to approve: the premium is already -2.14%. The change that was waiting for approval was cancelled.")
            _ = await waitFor("the pending change to leave") { model.pendingChange == nil }
        }
        // Restore, whatever happened above.
        model.premiumText = "-1.89"
        let restored = await model.proposePremium()
        if case .proposed = restored {} else { XCTFail("the seeded proposal could not be restored: \(String(describing: restored))") }
        _ = await waitFor("the restored pending change") {
            model.pendingChange?.proposedPercent == Decimal(string: "2.25") && model.pendingChange?.premiumPercent == Decimal(string: "-1.89")
        }
        XCTAssertEqual(model.pendingChangeText, "A change to 2.25% is waiting for approval in Requests.")
    }

    /// Registration opened and closed through the model; each change is seen through the bank listener. Restored to closed
    /// on every path (another test needs it closed).
    @MainActor
    func test_manager_settingsModel_registrationOpensThenClosesAgain() async throws {
        try await signIn("manager-1")
        guard let model = await loadedSettings() else { return }
        defer { model.stop() }
        XCTAssertEqual(model.registrationOpen, false, "seeded closed")
        await model.setRegistration(true)
        _ = await waitFor("the listener to show registration open") { model.registrationOpen == true }
        XCTAssertNil(model.registrationFailure)
        XCTAssertEqual(model.rateBreakdown?.premiumText, "-2.14%", "only allowNewUsers was sent: the premium did not move")
        await model.setRegistration(false)
        _ = await waitFor("the listener to show registration closed") { model.registrationOpen == false }
        // Restore on every path.
        if model.registrationOpen == true {
            await model.setRegistration(false)
            _ = await waitFor("registration closed again") { model.registrationOpen == false }
        }
        XCTAssertEqual(model.registrationOpen, false)
    }

    /// The manager turns a member's interest flag off and the accounts listener shows it; a member is refused. The seeded
    /// value (true) is restored on every path: other tests share the seed.
    func test_manager_setsInterestFlag_listenerShowsIt_memberIsRefused() async throws {
        try await signIn("manager-1")
        let box = watch { self.reads.accounts(onChange: $0) }
        func flag(_ r: Loadable<[Account]>) -> Bool? {
            if case .loaded(let all) = r { return all.first { $0.id == "member-2" }?.interestBearing }
            return nil
        }
        _ = await waitUntil(box) { flag($0) != nil }
        XCTAssertEqual(flag(box.latest), true, "seeded on")
        do {
            try await calls.setInterestBearing(key: OperationKey.new(), uid: "member-2", interestBearing: false)
            _ = await waitUntil(box) { flag($0) == false }
            XCTAssertEqual(flag(box.latest), false)
        } catch {
            XCTFail("manager could not turn the flag off: \(error)")
        }
        // Restore on every path.
        try await calls.setInterestBearing(key: OperationKey.new(), uid: "member-2", interestBearing: true)
        _ = await waitUntil(box) { flag($0) == true }
        XCTAssertEqual(flag(box.latest), true)
        try signOutNow()

        try await signIn("member-1")
        var memberSucceeded = false
        do {
            try await calls.setInterestBearing(key: OperationKey.new(), uid: "member-2", interestBearing: false)
            memberSucceeded = true
            XCTFail("a member must be refused")
        } catch let e as BankError {
            XCTAssertEqual(e, .managersOnly)
        }
        if memberSucceeded {
            // Put the shared seed back as the manager.
            try signOutNow()
            try await signIn("manager-1")
            try await calls.setInterestBearing(key: OperationKey.new(), uid: "member-2", interestBearing: true)
        }
    }

    /// Statements for a past month. The emulator sends no email (functions/lib/wiring.js: `lazyEmailSender` returns a function
    /// that only logs "Email skipped: running in the emulator" when `FUNCTIONS_EMULATOR` is set), so nothing leaves the machine;
    /// the accounts that have an address count as sent. Every account is accounted for, and the same key again is a replay.
    @MainActor
    func test_manager_settingsModel_statements_everyAccountAccountedFor_replayWithSameKeyIsRefused() async throws {
        try await signIn("manager-1")
        guard let model = await loadedSettings() else { return }
        defer { model.stop() }
        guard case .loaded(let accounts) = model.accounts else { return XCTFail("accounts") }
        let month = model.selectedMonth
        XCTAssertEqual(month, StatementMonth.current(now: Date()).previous)
        await model.sendStatements()
        let result = try XCTUnwrap(model.statementsResult, "failure: \(String(describing: model.statementsFailureText))")
        XCTAssertFalse(result.alreadyRequested)
        XCTAssertEqual(result.sent + result.skipped + result.failed.count, accounts.count, "every account is sent, skipped or failed")
        XCTAssertEqual(Set(result.sentUids + result.skippedUids + result.failed.map(\.uid)), Set(accounts.map(\.id)))
        XCTAssertEqual(model.statementLines.count, accounts.count)
        XCTAssertFalse(model.statementLines.contains { $0.name == SettingsModel.unknownAccountName })

        // The same key again (through the adapter, which the model does not re-use after success): a replay that sends nothing.
        let key = OperationKey.new()
        let first = try await calls.sendStatements(key: key, uid: nil, year: month.year, month: month.month)
        XCTAssertFalse(first.alreadyRequested)
        XCTAssertEqual(first.sent + first.skipped + first.failed.count, accounts.count)
        let replay = try await calls.sendStatements(key: key, uid: nil, year: month.year, month: month.month)
        XCTAssertTrue(replay.alreadyRequested)
        XCTAssertEqual(replay.sent, 0)
        XCTAssertEqual(replay.year, month.year)
        XCTAssertEqual(replay.month, month.month)
    }

    // MARK: Activity (the model with the real adapters; read only)

    /// Waits until the model has left `.loading`.
    @MainActor
    private func activityLoaded(_ model: ActivityModel) async {
        let end = Date().addingTimeInterval(15)
        while Date() < end {
            if case .loading = model.days {} else { return }
            try? await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("the first page never arrived")
    }

    @MainActor
    private func activityItems(_ model: ActivityModel) -> [ActivityItem] {
        if case .loaded(let days) = model.days { return days.flatMap(\.items) }
        return []
    }

    /// manager-1 pages through the whole log: the callables' entries first (newest first by created_at), then the seven archive
    /// entries the seed copies in the old bank's shape (by timestamp). No entry twice, the archive last, hasMore false at the end.
    @MainActor
    func test_manager_activityModel_pagesThroughNewEntriesThenTheArchive() async throws {
        try await signIn("manager-1")
        let model = ActivityModel(reads: reads)
        model.start()
        defer { model.stop() }
        await activityLoaded(model)
        guard case .loaded = model.days else { return XCTFail("\(model.days)") }
        XCTAssertGreaterThan(model.entryCount, 0)
        XCTAssertTrue(model.hasMore, "more than one page of new entries, then the archive")
        var guardCount = 0
        while model.hasMore, guardCount < 40 {
            await model.loadMore()
            XCTAssertNil(model.loadMoreError)
            guardCount += 1
        }
        XCTAssertFalse(model.hasMore, "false only once the archive is exhausted too")
        XCTAssertFalse(model.hasSkippedEntries)
        let items = activityItems(model)
        XCTAssertEqual(Set(items.map(\.id)).count, items.count, "no entry twice")
        XCTAssertGreaterThan(items.count, 30 + 7, "at least a second page of new entries was read")
        let archiveIds = ["archive-1", "archive-7", "archive-3", "archive-2", "archive-4", "archive-5", "archive-6"]   // newest timestamp first
        XCTAssertEqual(items.suffix(7).map(\.id), archiveIds, "the archive comes last, in its own order")
        XCTAssertFalse(items.dropLast(7).contains { $0.id.hasPrefix("archive-") })
        // Names arrive from the accounts listener; the sentences are true to the seeded data.
        let end = Date().addingTimeInterval(10)
        while Date() < end, activityItems(model).last?.sentence.hasPrefix("Pat") != true { try? await Task.sleep(nanoseconds: 50_000_000) }
        let sentences = Dictionary(uniqueKeysWithValues: activityItems(model).filter { $0.id.hasPrefix("archive-") }.map { ($0.id, $0.sentence) })
        XCTAssertEqual(sentences["archive-1"], "Robin signed in.")
        XCTAssertEqual(sentences["archive-2"], "Robin asked to withdraw $15.00: Movie tickets.")
        XCTAssertEqual(sentences["archive-3"], "Pat approved Robin's withdrawal of $15.00.")
        XCTAssertEqual(sentences["archive-4"], "Pat deposited $50.00 into Sam's account: Opening deposit.")
        XCTAssertEqual(sentences["archive-5"], "Pat ran the monthly interest.")
        XCTAssertEqual(sentences["archive-6"], "Pat signed in.")
        // The old house deposit is about the house account (Pat's), not the customer's whose withdrawal it was.
        XCTAssertEqual(sentences["archive-7"], "The bank deposited $15.00 into Pat's account: House deposit from customer withdrawal (Robin, Movie tickets).")
        XCTAssertFalse(model.namesUnavailable)
        // Seeded callables' entries read as sentences too (the seed's deposit into Robin's account).
        XCTAssertTrue(items.contains { $0.sentence == "Pat deposited $800.00 into Robin's account: Opening deposit." }, "\(items.prefix(5).map(\.sentence))")
    }

    /// A member is refused by the rules when reading the audit log: the model shows the error state, not an empty list.
    @MainActor
    func test_member_activityModel_isRefusedByTheRules_andShowsTheErrorState() async throws {
        try await signIn("member-1")
        let model = ActivityModel(reads: reads)
        model.start()
        defer { model.stop() }
        await activityLoaded(model)
        guard case .failed(let error) = model.days else { return XCTFail("expected the error state, got \(model.days)") }
        XCTAssertNotEqual(error, .offline, "the rules refused it; this is not a connection problem")
        XCTAssertFalse(model.isEmpty, "never \"No activity yet\" for a refused read")
        XCTAssertEqual(model.entryCount, 0)
    }

    // MARK: device registration (Task 15)

    private func devices(_ uid: String) -> CollectionReference {
        FirestoreStore.shared.lease().firestore.collection("banks").document("bank-1").collection("accounts").document(uid).collection("devices")
    }

    private func isPermissionDenied(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == FirestoreErrorDomain && ns.code == FirestoreErrorCode.permissionDenied.rawValue
    }

    /// The real rules accept the device document the app writes (only token, platform, updated_at), a refreshed token
    /// overwrites the same document, and the delete before sign-out removes it.
    func test_device_registerRefreshAndUnregister_areAcceptedByTheRules() async throws {
        try await signIn("member-1")
        let registrar = DeviceRegistrar(bankId: "bank-1", uid: "member-1", platform: "ios", deviceId: { "test-install-1" },
                                        store: FirebaseDeviceStore())
        try await registrar.register(token: "fcm-token-one")
        var snapshot = try await devices("member-1").document("test-install-1").getDocument()
        XCTAssertTrue(snapshot.exists)
        XCTAssertEqual(Set((snapshot.data() ?? [:]).keys), ["token", "platform", "updated_at"])
        XCTAssertEqual(snapshot.data()?["token"] as? String, "fcm-token-one")
        XCTAssertEqual(snapshot.data()?["platform"] as? String, "ios")
        XCTAssertTrue(snapshot.data()?["updated_at"] is Timestamp)
        try await registrar.register(token: "fcm-token-two")
        let all = try await devices("member-1").getDocuments()
        XCTAssertEqual(all.documents.map(\.documentID), ["test-install-1"], "a refreshed token overwrites the same document")
        snapshot = try await devices("member-1").document("test-install-1").getDocument()
        XCTAssertEqual(snapshot.data()?["token"] as? String, "fcm-token-two")
        try await registrar.unregister()
        let gone = try await devices("member-1").document("test-install-1").getDocument()
        XCTAssertFalse(gone.exists)
    }

    /// A write with an extra key, a missing token, an empty token or a wrong type is refused, and so is any write to another person's device path.
    func test_device_extraKeyOrOtherUsersPath_isRefusedByTheRules() async throws {
        try await signIn("member-1")
        let mine = devices("member-1").document("test-refused")
        let ok: [String: Any] = ["token": "t", "platform": "ios", "updated_at": Timestamp(date: Date())]
        for (label, data) in [("extra key", ok.merging(["note": "x"]) { $1 }), ("no token", ["platform": "ios"]),
                              ("empty token", ["token": ""]), ("token not a string", ["token": 5])] as [(String, [String: Any])] {
            do { try await mine.setData(data); XCTFail("\(label) was accepted") }
            catch { XCTAssertTrue(isPermissionDenied(error), "\(label): \(error)") }
        }
        let snapshot = try await mine.getDocument()
        XCTAssertFalse(snapshot.exists, "nothing was written")
        // Another person's device path: write and delete are both refused.
        let theirs = devices("member-2").document("test-refused")
        do { try await theirs.setData(ok); XCTFail("wrote to another person's device path") }
        catch { XCTAssertTrue(isPermissionDenied(error), "\(error)") }
        do { try await theirs.delete(); XCTFail("deleted on another person's device path") }
        catch { XCTAssertTrue(isPermissionDenied(error), "\(error)") }
        // The adapter reports the refusal as a BankError, never raw SDK text.
        let wrong = DeviceRegistrar(bankId: "bank-1", uid: "member-2", platform: "ios", deviceId: { "test-refused" }, store: FirebaseDeviceStore())
        do { try await wrong.register(token: "t"); XCTFail("registered under another uid") }
        catch let error as BankError { XCTAssertEqual(error, .retryable(code: "unknown", message: "Notifications could not be set up on this device.")) }
        catch { XCTFail("not a BankError: \(error)") }
    }

    // MARK: sign-out clears the saved data

    /// The app saves data on disk; the emulator environment normally keeps it in memory. These tests need the disk.
    private func useSavedDataOnDisk() async throws {
        let store = FirestoreStore.shared
        store.setSettings { McDuckBankApp.emulatorFirestoreSettings(cache: PersistentCacheSettings()) }
        try await store.clearSavedData()
        reads = FirebaseBankReads(bankId: "bank-1")
        addTeardownBlock {
            store.setSettings { McDuckBankApp.emulatorFirestoreSettings(cache: MemoryCacheSettings()) }
            try await store.clearSavedData()
        }
    }

    /// Files of Firestore's store on this device.
    private func savedFiles() throws -> Int {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let found = FileManager.default.enumerator(at: support.appendingPathComponent("firestore"), includingPropertiesForKeys: [.isRegularFileKey])
        return (found?.allObjects as? [URL] ?? []).filter { (try? $0.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true }.count
    }

    private func isCached(account uid: String) async -> Bool {
        let ref = FirestoreStore.shared.lease().firestore.collection("banks").document("bank-1").collection("accounts").document(uid)
        return (try? await ref.getDocument(source: .cache))?.exists == true
    }

    /// The whole path through `Session`, with two windows listening when the person signs out: nothing of Robin's is left on
    /// the device, and Sam, then Robin again, sign in during the same launch and read from the server.
    @MainActor
    func test_signOut_clearsTheSavedData_andTheNextPersonReadsInTheSameLaunch() async throws {
        try await useSavedDataOnDisk()
        let name = "EmulatorTests.savedData"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defaults.removePersistentDomain(forName: name)
        addTeardownBlock { defaults.removePersistentDomain(forName: name) }
        let owners = UserDefaultsSavedDataOwnerStore(defaults: defaults)
        let session = Session(auth: auth, calls: calls, savedData: SavedDataKeeper(data: FirestoreStore.shared, owners: owners))

        try await auth.signInAsTestUser("member-1")
        await session.start()
        guard case .signedIn(let robin) = session.state else { return XCTFail("\(session.state)") }
        XCTAssertEqual(robin.uid, "member-1")
        XCTAssertEqual(owners.load(), .person(uid: "member-1"))
        let otherWindow = FirebaseBankReads(bankId: "bank-1")
        let first = watch { self.reads.account(uid: "member-1", onChange: $0) }
        let second = watch { otherWindow.account(uid: "member-1", onChange: $0) }
        let rows = watch { otherWindow.recentRows(uid: "member-1", limit: 5, onChange: $0) }
        for box in [first, second] { _ = await waitUntil(box) { if case .loaded = $0 { return true } else { return false } } }
        _ = await waitUntil(rows) { if case .loaded(let r) = $0 { return !r.isEmpty } else { return false } }
        let cachedWhileSignedIn = await isCached(account: "member-1")
        XCTAssertTrue(cachedWhileSignedIn)
        XCTAssertGreaterThan(try savedFiles(), 0, "the data really is on disk")

        await session.signOut(before: {})
        XCTAssertEqual(session.state, .signedOut)
        XCTAssertEqual(owners.load(), .nobody)
        XCTAssertEqual(try savedFiles(), 0)
        let cachedAfter = await isCached(account: "member-1")
        XCTAssertFalse(cachedAfter)
        let cachedRows = try await FirestoreStore.shared.lease().firestore.collection("banks").document("bank-1")
            .collection("transactions").whereField("user_id", isEqualTo: "member-1").getDocuments(source: .cache)
        XCTAssertTrue(cachedRows.isEmpty)

        for (uid, balanceIsPositive) in [("member-2", true), ("member-1", true)] {
            try await auth.signInAsTestUser(uid)
            await session.start()
            guard case .signedIn(let id) = session.state else { return XCTFail("\(session.state)") }
            XCTAssertEqual(id.uid, uid)
            let windows = [FirebaseBankReads(bankId: "bank-1"), FirebaseBankReads(bankId: "bank-1")]
            for window in windows {
                let mine = watch { window.account(uid: uid, onChange: $0) }
                let value = await waitUntil(mine) { if case .loaded = $0 { return true } else { return false } }
                guard case .loaded(let account) = value else { return }
                XCTAssertEqual(account.balance.value > 0, balanceIsPositive)
                let page = try await window.rowsPage(uid: uid, after: nil, limit: 1)
                XCTAssertEqual(page.rows.count, 1)
            }
            await session.signOut(before: {})
            XCTAssertEqual(try savedFiles(), 0)
        }
    }

    /// What a window or a slow task still does with reads made before the clear: an answer, never a crash, a hang, or a query
    /// on the next person's store.
    func test_readsFromBeforeAClear_answerOffline() async throws {
        try await useSavedDataOnDisk()
        try await signIn("member-1")
        let old = try XCTUnwrap(reads)
        let live = old.account(uid: "member-1") { _ in }
        let page = try await old.rowsPage(uid: "member-1", after: nil, limit: 1)
        XCTAssertNotNil(page.next)
        let oldDevices = FirebaseDeviceStore()   // of the sign-in that is about to end
        // A request that can get no answer, open when the store is cleared.
        try await FirestoreStore.shared.lease().firestore.disableNetwork()
        let device = Task { try await FirebaseDeviceStore().delete(bankId: "bank-1", uid: "member-1", deviceId: "never-answered") }
        try await Task.sleep(nanoseconds: 300_000_000)
        try await FirestoreStore.shared.clearSavedData()
        do { try await device.value; XCTFail("no server had it") } catch { XCTAssertEqual(error as? BankError, .offline) }

        do {
            try await oldDevices.set(bankId: "bank-1", uid: "member-1", deviceId: "late", fields: ["token": .string("t"), "platform": .string("ios"), "updated_at": .timestamp(Date())])
            XCTFail("a late write of an ended sign-in reached the new store")
        } catch { XCTAssertEqual(error as? BankError, .offline) }

        live.stop()
        let late = watch { old.account(uid: "member-1", onChange: $0) }
        let lateList = watch { old.recentRows(uid: "member-1", limit: 5, onChange: $0) }
        let a = await waitUntil(late) { if case .loading = $0 { return false } else { return true } }
        let b = await waitUntil(lateList) { if case .loading = $0 { return false } else { return true } }
        XCTAssertEqual(a, .failed(.offline))
        XCTAssertEqual(b, .failed(.offline))
        do { _ = try await old.rowsPage(uid: "member-1", after: page.next, limit: 1); XCTFail("read on a closed store") }
        catch { XCTAssertEqual(error as? BankError, .offline) }

        reads = FirebaseBankReads(bankId: "bank-1")
        let again = await account("member-1")
        XCTAssertEqual(again?.displayName, "Robin")
    }

    // MARK: unreadable documents

    /// Writes (or deletes) a document in the Firestore emulator as its owner, which bypasses the rules: the only way to make
    /// a document the app cannot read, because the server's own writes never produce one.
    private func emulatorDocument(_ path: String, fields: [String: Any]?) async throws {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:8181/v1/projects/demo-mcduck/databases/(default)/documents/\(path)")!)
        request.setValue("Bearer owner", forHTTPHeaderField: "Authorization")
        if let fields {
            request.httpMethod = "PATCH"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: ["fields": fields])
        } else {
            request.httpMethod = "DELETE"
        }
        let (_, response) = try await URLSession.shared.data(for: request)
        XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200, "emulator write of \(path)")
    }

    /// One made-up account without its balance fields and one made-up pending request without its amount: the readable ones
    /// still show, each list says how many could not be read, and the bank's held total is not shown as if complete. When
    /// the documents are gone the lines go and the total is back.
    @MainActor
    func test_manager_unreadableAccountAndRequest_areCountedAndSaid_andTheHeldTotalIsNotShownAsComplete() async throws {
        let accountPath = "banks/bank-1/accounts/unreadable-test-account"
        let requestPath = "banks/bank-1/withdrawal_tasks/unreadable-test-request"
        try await emulatorDocument(accountPath, fields: ["displayName": ["stringValue": "Corrupt Test"]])
        try await emulatorDocument(requestPath, fields: ["status": ["stringValue": "pending"], "user_id": ["stringValue": "member-1"],
                                                         "created_at": ["timestampValue": "2026-12-01T12:00:00Z"]])
        var cleaned = false
        func clean() async {
            guard !cleaned else { return }
            cleaned = true
            try? await emulatorDocument(accountPath, fields: nil)
            try? await emulatorDocument(requestPath, fields: nil)
        }
        addTeardownBlock { await clean() }
        try await signIn("manager-1")

        let customers = CustomersModel(identity: manager, reads: reads)
        customers.start()
        defer { customers.stop() }
        let requests = RequestsModel(identity: manager, reads: reads, calls: calls)
        requests.start()
        defer { requests.stop() }
        let summary = BankSummaryModel(identity: manager, reads: reads)
        summary.start()
        defer { summary.stop() }

        func eventually(_ what: String, _ ok: @MainActor () -> Bool) async {
            for _ in 0..<200 where !ok() { try? await Task.sleep(nanoseconds: 50_000_000) }
            XCTAssertTrue(ok(), what)
        }
        await eventually("accounts line") { customers.unreadableAccountsText == "1 account could not be read." }
        await eventually("requests line") { requests.unreadableRequestsText == "1 request could not be read." }
        guard case .loaded(let rows) = customers.rows else { return XCTFail("customers \(customers.rows)") }
        XCTAssertTrue(["member-1", "member-2"].allSatisfy { id in rows.contains { $0.id == id } }, "the readable customers still show")
        XCTAssertFalse(rows.contains { $0.id == "unreadable-test-account" })
        guard case .loaded(let items) = requests.items else { return XCTFail("requests \(requests.items)") }
        XCTAssertTrue(items.contains { $0.id == "seed-request-member-1-0001" }, "the readable request still shows")
        XCTAssertFalse(items.contains { $0.id == "unreadable-test-request" })
        await eventually("waiting line") { summary.unreadableWaitingTexts.requests == "1 request could not be read." }
        await eventually("held is not shown as complete") {
            if case .failed(let e) = summary.held { return e == .retryable(code: "incomplete-accounts", message: "Some accounts could not be read.") }
            return false
        }

        await clean()
        await eventually("lines go away") { customers.unreadableAccountsText == nil && requests.unreadableRequestsText == nil }
        await eventually("held is back") { if case .loaded = summary.held { return true } else { return false } }
    }
}
