import XCTest
@testable import BankCore

/// Fix round 1: paths, raw SDK faults, the ledger, the scrub forms, the DSN shape.
final class ErrorReportingFaultsTests: XCTestCase {
    private let macPath = "/Users/robin/Downloads/McDuck Bank.app/Contents/MacOS/McDuck Bank"

    // MARK: paths

    func test_lastPathComponent() {
        XCTAssertEqual(ReportPolicy.lastPathComponent(macPath), "McDuck Bank")
        XCTAssertEqual(ReportPolicy.lastPathComponent("/Users/robin/Library/Frameworks/Sentry.framework/Sentry"), "Sentry")
        XCTAssertEqual(ReportPolicy.lastPathComponent("/Users/robin/Downloads/"), "Downloads")
        XCTAssertEqual(ReportPolicy.lastPathComponent("Sentry"), "Sentry")
        XCTAssertEqual(ReportPolicy.lastPathComponent(""), "")
        XCTAssertEqual(ReportPolicy.lastPathComponent("/"), "")
    }

    func test_scrubField_reducesAWholePath_andScrubsOtherText() {
        XCTAssertEqual(ReportPolicy.scrubField(macPath), "McDuck Bank")
        XCTAssertEqual(ReportPolicy.scrubField("~/Desktop/x"), "x")
        XCTAssertEqual(ReportPolicy.scrubField("Owes $5.00"), "Owes [amount]")
        XCTAssertEqual(ReportPolicy.scrubField("/single"), "/single", "one slash is not a path of components")
    }

    func test_scrub_removesPathsInsideText_butNotUrlsOrAndOr() {
        let out = ReportPolicy.scrub("Crash in \(macPath) at start")
        XCTAssertFalse(out.contains("robin"))
        XCTAssertFalse(out.contains("Downloads"))
        XCTAssertFalse(ReportPolicy.scrub("opened /Users/robin smith/x").contains("robin"))
        XCTAssertFalse(ReportPolicy.scrub("opened ~/Documents/robin/x").contains("robin"))
        XCTAssertEqual(ReportPolicy.scrub("this and/or that"), "this and/or that")
        XCTAssertEqual(ReportPolicy.scrub("see https://host.example/a/b"), "see https://host.example/a/b")
        XCTAssertEqual(ReportPolicy.scrub("1/2 done"), "1/2 done")
    }

    func test_scrubContexts_dropsHostsAndDeviceNames_reducesPaths_keepsNumbers() {
        let input: [String: [String: Any]] = [
            "device": ["name": "Robin's Mac", "model": "Mac14,2", "memory_size": 17_179_869_184, "simulator": false,
                       "host": "robins-mac.local", "device_app_hash": "abc"],
            "app": ["app_name": "McDuck Bank", "app_id": "UUID-1", "executable_path": macPath, "app_build": "34"],
            "runtime": ["nested": ["path": "/Users/robin/x/y"], "list": ["/Users/robin/a/b", 5]],
            "weird": ["date": Date()],
        ]
        let out = ReportPolicy.scrubContexts(input)
        let flat = "\(out)"
        for secret in ["Robin", "robin", "Downloads", "robins-mac", "UUID-1", "abc"] { XCTAssertFalse(flat.contains(secret), secret) }
        XCTAssertEqual(out["device"]?["model"] as? String, "Mac14,2")
        XCTAssertEqual((out["device"]?["memory_size"] as? NSNumber)?.int64Value, 17_179_869_184)
        XCTAssertNil(out["device"]?["name"])
        XCTAssertEqual(out["app"]?["executable_path"] as? String, "McDuck Bank")
        XCTAssertEqual(out["app"]?["app_name"] as? String, "McDuck Bank")
        XCTAssertNil(out["weird"]?["date"])
    }

    func test_nameKeyIsDroppedOnlyFromTheDeviceContext() {
        let out = ReportPolicy.scrubContexts(["os": ["name": "macOS"], "device": ["name": "Robin's Mac"]])
        XCTAssertEqual(out["os"]?["name"] as? String, "macOS")
        XCTAssertNil(out["device"]?["name"])
    }

    // MARK: scrub forms

    func test_scrub_moreMoneyForms() {
        XCTAssertEqual(ReportPolicy.scrub("Pay $.50 now"), "Pay [amount] now")
        XCTAssertEqual(ReportPolicy.scrub("Pay $ 5.00 now"), "Pay [amount] now")
        XCTAssertEqual(ReportPolicy.scrub("Owes -$ 5.00."), "Owes [amount].")
        XCTAssertEqual(ReportPolicy.scrub("Owes $ -5.00"), "Owes [amount]")
        XCTAssertEqual(ReportPolicy.scrub("Pay $1,234.56, then $7."), "Pay [amount], then [amount].")
        XCTAssertEqual(ReportPolicy.scrub("price in $"), "price in $", "a bare sign is not money")
    }

    // MARK: DSN shape

    func test_dsnMustBeWellFormed() {
        XCTAssertTrue(ReportingStart.isWellFormed("https://publickey@host.invalid/1"))
        XCTAssertTrue(ReportingStart.shouldStart(dsn: " https://publickey@host.invalid/12\n", isEmulator: false))
        for bad in ["", "https:", "https://", "https://host.invalid/1", "https://key@/1", "https://key@host.invalid",
                    "key@host.invalid/1", "ftp://key@host.invalid/1", "not a dsn", "$(SENTRY_DSN_STAGE)", "https:/$()/key@h/1"] {
            XCTAssertFalse(ReportingStart.isWellFormed(bad), bad)
            XCTAssertFalse(ReportingStart.shouldStart(dsn: bad, isEmulator: false), bad)
        }
        XCTAssertFalse(ReportingStart.shouldStart(dsn: "https://publickey@host.invalid/1", isEmulator: true))
    }

    // MARK: raw (domain, code) policy, one row per decision

    private typealias Row = (domain: String, code: Int, source: FaultSource, msg: Bool, report: Bool)
    private let fs = SDKErrorDomain.firestore, fn = SDKErrorDomain.functions

    func test_rawPolicy_callables() {
        var rows: [Row] = []
        for c in [1, 4, 10, 14] { rows.append((fn, c, .callable, false, false)); rows.append((fn, c, .callable, true, false)) }
        for c in [7, 16] { rows.append((fn, c, .callable, false, false)); rows.append((fn, c, .callable, true, false)) }
        for c in [3, 5, 6, 9, 11] { rows.append((fn, c, .callable, true, false)); rows.append((fn, c, .callable, false, true)) }
        for c in [2, 8, 12, 13, 15, 99] { rows.append((fn, c, .callable, true, true)); rows.append((fn, c, .callable, false, true)) }
        check(rows)
    }

    func test_rawPolicy_reads() {
        var rows: [Row] = []
        for c in [1, 4, 10, 14, 7, 16] { rows.append((fs, c, .read, false, false)) }
        for c in [3, 5, 6, 9, 11, 2, 8, 12, 13, 15, 99] { rows.append((fs, c, .read, false, true)); rows.append((fs, c, .read, true, true)) }
        check(rows)
    }

    func test_rawPolicy_authUrlAndOthers() {
        var rows: [Row] = []
        for c in [17020, 17005, 17011, 17021, 17017, 17058, 17012, 17010] { rows.append((SDKErrorDomain.auth, c, .auth, false, false)) }
        for c in [17999, 17004, 17006, 1] { rows.append((SDKErrorDomain.auth, c, .auth, false, true)) }
        for c in [-5, -4] { rows.append((SDKErrorDomain.googleSignIn, c, .auth, false, false)) }
        for c in [-1, -2, -3, -7] { rows.append((SDKErrorDomain.googleSignIn, c, .auth, false, true)) }
        for c in [-1009, -1001, -1004, 0] { for s in [FaultSource.callable, .read, .auth] { rows.append((SDKErrorDomain.url, c, s, false, false)) } }
        rows.append(("SomeOtherDomain", 7, .read, false, true))
        rows.append(("SomeOtherDomain", 14, .callable, true, true))
        check(rows)
    }

    private func check(_ rows: [Row], file: StaticString = #filePath, line: UInt = #line) {
        for r in rows {
            XCTAssertEqual(ReportPolicy.shouldReport(domain: r.domain, code: r.code, source: r.source, hasServerMessage: r.msg), r.report,
                           "\(r.domain) \(r.code) \(r.source) message:\(r.msg)", file: file, line: line)
        }
    }

    // MARK: FaultReporter and the ledger

    func test_faultReporter_reportsAFaultOnce_withDomainAndCodeOnly() {
        let rec = RecordingReporter()
        let ledger = ReportedLedger()
        let f = FaultReporter(screen: "t-reads-1", reporter: rec, ledger: ledger)
        let thrown = BankError.refused("This could not be loaded.")
        for _ in 0..<3 { XCTAssertEqual(f.raw(domain: fs, code: 9, source: .read, action: "page", thrown: thrown), thrown) }
        guard rec.reports.count == 1 else { return XCTFail("reports: \(rec.reports.count)") }
        XCTAssertEqual(rec.reports[0].error as? RawFault, RawFault(domain: fs, code: 9))
        XCTAssertEqual(rec.reports[0].context.screen, "t-reads-1")
        XCTAssertEqual(rec.reports[0].context.action, "page")
        XCTAssertNil(rec.reports[0].context.serverCode)
        let event = ReportPolicy.event(for: rec.reports[0].error, context: rec.reports[0].context)
        XCTAssertEqual(event.message, "t-reads-1/page FIRFirestoreErrorDomain 9")
    }

    func test_faultReporter_expectedErrorsAreNotReported_butAreNoted() {
        let rec = RecordingReporter()
        let ledger = ReportedLedger()
        let f = FaultReporter(screen: "t-calls-1", reporter: rec, ledger: ledger)
        f.raw(domain: fn, code: 14, source: .callable, action: "x", thrown: .offline)
        XCTAssertTrue(rec.reports.isEmpty)
        XCTAssertTrue(ledger.consume(.offline), "the model must not report it either")
        XCTAssertFalse(ledger.consume(.offline), "used once")
    }

    func test_faultReporter_differentActionsAndKinds_areDifferentReports() {
        let rec = RecordingReporter()
        let f = FaultReporter(screen: "t-calls-2", reporter: rec, ledger: ReportedLedger())
        f.raw(domain: fn, code: 13, source: .callable, action: "a", thrown: .offline)
        f.raw(domain: fn, code: 13, source: .callable, action: "b", thrown: .offline)
        f.raw(domain: fn, code: 15, source: .callable, action: "b", thrown: .offline)
        XCTAssertEqual(rec.reports.count, 3)
    }

    func test_faultReporter_hostileDomainNeverReachesTheEvent() {
        let rec = RecordingReporter()
        let f = FaultReporter(screen: "t-calls-3", reporter: rec, ledger: ReportedLedger())
        f.raw(domain: "accounts/uid-secret robin@example.com", code: 5, source: .read, action: "a", thrown: .offline)
        guard let r = rec.reports.first else { return XCTFail("not reported") }
        let event = ReportPolicy.event(for: r.error, context: r.context)
        XCTAssertFalse(event.message.contains("uid-secret"))
        XCTAssertFalse(event.message.contains("robin"))
    }

    func test_faultReporter_decodeAndFixed() {
        let rec = RecordingReporter()
        let f = FaultReporter(screen: "t-reads-2", reporter: rec, ledger: ReportedLedger())
        f.decode(DecodeError(path: "transactions/uid-abc", field: "direction"), action: "listener")
        f.decode(DecodeError(path: "transactions/uid-def", field: "direction"), action: "listener")
        f.fixed("unrecognised-role", action: "identity")
        XCTAssertEqual(rec.reports.count, 2)
        XCTAssertEqual(rec.reports[0].error as? DecodeFailure, DecodeFailure(collection: "transactions", field: "direction"))
        XCTAssertEqual(rec.reports[1].error as? FixedFault, FixedFault("unrecognised-role"))
    }

    func test_ledger_expiresAfterTwoMinutes_andIsBounded() {
        final class Clock: @unchecked Sendable { var t = Date(timeIntervalSince1970: 1_700_000_000) }
        let clock = Clock()
        let ledger = ReportedLedger(now: { clock.t })
        ledger.note(.offline)
        clock.t.addTimeInterval(121)
        XCTAssertFalse(ledger.consume(.offline))
        for i in 0..<100 { ledger.note(.refused("m\(i)")) }
        XCTAssertFalse(ledger.consume(.refused("m0")), "the oldest entries are dropped past 64")
        XCTAssertTrue(ledger.consume(.refused("m99")))
    }

    @MainActor func test_failureReporter_doesNotReportWhatAnAdapterAlreadyJudged() {
        let rec = RecordingReporter()
        let ledger = ReportedLedger()
        let f = FailureReporter(screen: "home", reporter: rec, ledger: ledger)
        let e = BankError.retryable(code: "internal", message: "The server could not complete this request.")
        ledger.note(e)
        f.failed(e, action: "a")
        XCTAssertTrue(rec.reports.isEmpty, "the adapter reported the raw error")
        f.failed(e, action: "a")
        XCTAssertEqual(rec.reports.count, 1, "the same error from somewhere else is still a fault")
    }

    @MainActor func test_failureReporter_defaultLedgerIsTheSharedOne() {
        let rec = RecordingReporter()
        let f = FailureReporter(screen: "home", reporter: rec)
        let e = BankError.retryable(code: "internal", message: "shared-ledger-probe")
        ReportedLedger.shared.note(e)
        f.failed(e, action: "a")
        XCTAssertTrue(rec.reports.isEmpty)
    }

    func test_fixedFaultAndRawFault_events() {
        let ctx = ReportContext(screen: "session", action: "identity", serverCode: nil)
        XCTAssertEqual(ReportPolicy.event(for: FixedFault("unrecognised-role"), context: ctx).message, "session/identity fault unrecognised-role")
        XCTAssertEqual(ReportPolicy.event(for: FixedFault("Robin's role"), context: ctx).message, "session/identity fault unknown")
        XCTAssertTrue(ReportPolicy.shouldReport(any: RawFault(domain: fs, code: 9)))
    }
}
