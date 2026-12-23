import XCTest
@testable import BankCore

final class RecordingReporter: ErrorReporting, @unchecked Sendable {
    private let lock = NSLock()
    private var _reports: [(error: Error, context: ReportContext)] = []
    var reports: [(error: Error, context: ReportContext)] { lock.withLock { _reports } }
    func report(_ error: Error, context: ReportContext) { lock.withLock { _reports.append((error, context)) } }
}

final class ErrorReportingTests: XCTestCase {
    // MARK: shouldReport, one test per BankError case

    func test_refusalsAreNotReported() {
        XCTAssertFalse(ReportPolicy.shouldReport(.refused("Not enough available balance.")))
        XCTAssertFalse(ReportPolicy.shouldReport(.registrationClosed))
        XCTAssertFalse(ReportPolicy.shouldReport(.managersOnly))
        XCTAssertFalse(ReportPolicy.shouldReport(.keyReused))
    }

    func test_signedOutAndNotInABank_areNotReported() {
        XCTAssertFalse(ReportPolicy.shouldReport(.notSignedIn))
        XCTAssertFalse(ReportPolicy.shouldReport(.notInABank))
    }

    func test_offlineIsNotReported() { XCTAssertFalse(ReportPolicy.shouldReport(.offline)) }

    func test_internalIsReported() {
        XCTAssertTrue(ReportPolicy.shouldReport(.retryable(code: "internal", message: "The server could not complete this request.")))
    }

    func test_expectedRetryableCodesAreNotReported() {
        for code in ["aborted", "unavailable", "deadline-exceeded"] {
            XCTAssertFalse(ReportPolicy.shouldReport(.retryable(code: code, message: "x")), code)
        }
    }

    func test_unknownAndLocalRetryableCodesAreReported() {
        for code in ["unknown", "incomplete-history", "sign-out-failed", "something-new", ""] {
            XCTAssertTrue(ReportPolicy.shouldReport(.retryable(code: code, message: "x")), code)
        }
    }

    func test_nonBankErrorsAreReported_cancellationIsNot() {
        struct Odd: Error {}
        XCTAssertTrue(ReportPolicy.shouldReport(any: Odd()))
        XCTAssertTrue(ReportPolicy.shouldReport(any: DecodeFailure(collection: "transactions", field: "direction")))
        XCTAssertFalse(ReportPolicy.shouldReport(any: CancellationError()))
        XCTAssertFalse(ReportPolicy.shouldReport(any: URLError(.notConnectedToInternet)))
        XCTAssertFalse(ReportPolicy.shouldReport(any: NSError(domain: "FIRFirestoreErrorDomain", code: 14)))
        XCTAssertTrue(ReportPolicy.shouldReport(any: NSError(domain: "FIRFirestoreErrorDomain", code: 13)))
        XCTAssertFalse(ReportPolicy.shouldReport(any: BankError.offline))
        XCTAssertTrue(ReportPolicy.shouldReport(any: BankError.retryable(code: "internal", message: "x")))
    }

    // MARK: decode failures

    func test_decodeErrorIsReported_withFieldNotValue() {
        let failure = DecodeFailure(path: "transactions/uid-abc123", field: "direction")
        XCTAssertEqual(failure.collection, "transactions")
        XCTAssertEqual(failure.field, "direction")
        let ctx = ReportContext(screen: "transactions", action: "firstPage", serverCode: nil)
        let event = ReportPolicy.event(for: failure, context: ctx)
        XCTAssertTrue(event.message.contains("transactions"))
        XCTAssertTrue(event.message.contains("direction"))
        XCTAssertFalse(event.message.contains("uid-abc123"))
        XCTAssertFalse(event.tags.values.contains { $0.contains("uid-abc123") })
    }

    func test_decodeFailure_dropsUnsafeNames() {
        XCTAssertEqual(DecodeFailure(path: "", field: "").collection, "unknown")
        XCTAssertEqual(DecodeFailure(path: "", field: "").field, "unknown")
        XCTAssertEqual(DecodeFailure(path: "uid-abc123", field: "x").collection, "unknown", "a bare document id is not a collection")
        XCTAssertEqual(DecodeFailure(path: "robin@example.com/x", field: "$20.00").collection, "unknown")
        XCTAssertEqual(DecodeFailure(path: "a/b", field: "$20.00").field, "unknown")
    }

    // MARK: scrub

    func test_scrub_removesMoneyAndEmail() {
        let out = ReportPolicy.scrub("Robin asked for $20.00: gift, robin@example.com")
        XCTAssertFalse(out.contains("20.00"))
        XCTAssertFalse(out.contains("gift"))
        XCTAssertFalse(out.contains("robin@example.com"))
    }

    func test_scrub_money() {
        XCTAssertEqual(ReportPolicy.scrub("Balance $1,234.56 now"), "Balance [amount] now")
        XCTAssertEqual(ReportPolicy.scrub("Owes -$5.00 today"), "Owes [amount] today")
        XCTAssertEqual(ReportPolicy.scrub("Owes $-5.00 today"), "Owes [amount] today")
        XCTAssertEqual(ReportPolicy.scrub("Pay $7 and $1,000,000.5"), "Pay [amount] and [amount]")
        XCTAssertEqual(ReportPolicy.scrub("Cost -$1,234.56"), "Cost [amount]")
    }

    func test_scrub_severalEmails() {
        XCTAssertEqual(ReportPolicy.scrub("a.b+c@example.com and sam@mail.example.org"), "[email] and [email]")
    }

    func test_scrub_cutsAtFirstColonSpace() {
        XCTAssertEqual(ReportPolicy.scrub("Not enough funds: Robin has $3.00: more"), "Not enough funds: [removed]")
    }

    func test_scrub_textWithoutColonSpaceKeepsItsWords() {
        XCTAssertEqual(ReportPolicy.scrub("The bank was busy"), "The bank was busy")
        XCTAssertEqual(ReportPolicy.scrub("code:internal"), "code:internal")
    }

    func test_scrub_emptyAndWhitespace() {
        XCTAssertEqual(ReportPolicy.scrub(""), "")
        XCTAssertEqual(ReportPolicy.scrub("   "), "   ")
    }

    func test_scrub_moneyAndEmailBeforeTheCutAreRemoved() {
        XCTAssertEqual(ReportPolicy.scrub("sam@example.com owes $2.00: x"), "[email] owes [amount]: [removed]")
    }

    // MARK: events

    func test_serverCode_isOnlyACodeWord() {
        XCTAssertEqual(ReportPolicy.serverCode(for: BankError.retryable(code: "internal", message: "Robin $5.00")), "internal")
        XCTAssertEqual(ReportPolicy.serverCode(for: BankError.retryable(code: "robin@example.com", message: "")), "other")
        XCTAssertNil(ReportPolicy.serverCode(for: BankError.offline))
        XCTAssertNil(ReportPolicy.serverCode(for: NSError(domain: "x", code: 1)))
    }

    func test_event_neverCarriesTheBankErrorMessage() {
        let e = BankError.retryable(code: "internal", message: "Robin asked for $20.00: gift, robin@example.com")
        let event = ReportPolicy.event(for: e, context: ReportContext(screen: "home", action: "cancel", serverCode: "internal"))
        XCTAssertFalse(event.message.contains("Robin"))
        XCTAssertFalse(event.message.contains("20.00"))
        XCTAssertEqual(event.tags["screen"], "home")
        XCTAssertEqual(event.tags["action"], "cancel")
        XCTAssertEqual(event.tags["server_code"], "internal")
        XCTAssertTrue(event.message.contains("internal"))
    }

    func test_event_foreignErrorsCarryDomainAndCodeNotText() {
        let ns = NSError(domain: "FIRFirestoreErrorDomain", code: 13,
                         userInfo: [NSLocalizedDescriptionKey: "Missing permissions for accounts/uid-secret-1"])
        let event = ReportPolicy.event(for: ns, context: ReportContext(screen: "home", action: nil, serverCode: nil))
        XCTAssertTrue(event.message.contains("FIRFirestoreErrorDomain"))
        XCTAssertTrue(event.message.contains("13"))
        XCTAssertFalse(event.message.contains("uid-secret-1"))
        XCTAssertNil(event.tags["action"])
    }

    func test_event_unsafeDomainIsDropped() {
        let ns = NSError(domain: "accounts/uid-secret-1 robin@example.com", code: 2)
        let event = ReportPolicy.event(for: ns, context: ReportContext(screen: "home", action: nil, serverCode: nil))
        XCTAssertFalse(event.message.contains("uid-secret-1"))
        XCTAssertFalse(event.message.contains("robin"))
    }

    // MARK: DSN

    func test_noDSN_reporterIsNoOp() {
        for dsn in [nil, "", "   ", "\n\t"] as [String?] {
            XCTAssertFalse(ReportingStart.shouldStart(dsn: dsn, isEmulator: false), "\(String(describing: dsn))")
        }
        // The no-op reporter does nothing observable and cannot fail.
        NoOpReporter().report(BankError.offline, context: ReportContext(screen: "home", action: nil, serverCode: nil))
    }

    func test_emulatorNeverStarts_evenWithADSN() {
        XCTAssertFalse(ReportingStart.shouldStart(dsn: "https://publickey@host.invalid/1", isEmulator: true))
        XCTAssertTrue(ReportingStart.shouldStart(dsn: "https://publickey@host.invalid/1", isEmulator: false))
    }

    func test_xcodeUnexpandedVariableIsNotADSN() {
        XCTAssertFalse(ReportingStart.shouldStart(dsn: "$(SENTRY_DSN)", isEmulator: false))
    }

    // MARK: FailureReporter

    @MainActor func test_failureReporter_reportsOncePerFailureKind_andSkipsExpected() {
        let rec = RecordingReporter()
        let f = FailureReporter(screen: "home", reporter: rec)
        let internalError = BankError.retryable(code: "internal", message: "x")
        f.failed(internalError, action: "history")
        f.failed(internalError, action: "history")
        XCTAssertEqual(rec.reports.count, 1, "a retry loop reports once")
        f.failed(internalError, action: "cancel")
        XCTAssertEqual(rec.reports.count, 2, "another action is another failure")
        f.failed(BankError.offline, action: "x")
        f.failed(BankError.refused("no"), action: "x")
        f.failed(BankError.retryable(code: "unavailable", message: "x"), action: "x")
        XCTAssertEqual(rec.reports.count, 2)
        XCTAssertEqual(rec.reports[0].context.screen, "home")
        XCTAssertEqual(rec.reports[0].context.action, "history")
        XCTAssertEqual(rec.reports[0].context.serverCode, "internal")
    }
}
