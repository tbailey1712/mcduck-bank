import XCTest
import Sentry
import FirebaseAuth
import FirebaseFirestore
import FirebaseFunctions
import GoogleSignIn
import BankCore
@testable import McDuckBank

/// The Sentry adapter's pure decisions. Nothing here starts the SDK or uses a DSN.
final class ErrorReportingAppTests: XCTestCase {
    /// Never passed to the SDK or the network: only to the pure start decision. `.invalid` never resolves.
    private static let wellFormed = "https://publickey@host.invalid/1"
    private let macPath = "/Users/robin/Downloads/McDuck Bank.app/Contents/MacOS/McDuck Bank"

    func test_noDSN_neverStarts_inAnyEnvironment() {
        for env in [AppEnvironment.emulator, .stage, .production] {
            for dsn in [nil, "", "  ", "$(SENTRY_DSN_STAGE)"] as [String?] {
                XCTAssertFalse(AppReporting.shouldStart(dsn: dsn, environment: env, underTests: false), "\(env) \(String(describing: dsn))")
            }
        }
    }

    func test_emulator_andTests_neverStart_evenWithAValue() {
        XCTAssertFalse(AppReporting.shouldStart(dsn: Self.wellFormed, environment: .emulator, underTests: false))
        XCTAssertFalse(AppReporting.shouldStart(dsn: Self.wellFormed, environment: .stage, underTests: true))
        XCTAssertTrue(AppReporting.shouldStart(dsn: Self.wellFormed, environment: .stage, underTests: false))
        XCTAssertTrue(AppReporting.shouldStart(dsn: Self.wellFormed, environment: .production, underTests: false))
    }

    func test_thisTestRun_isRecognisedAsTests_andReportingIsANoOp() {
        XCTAssertTrue(AppReporting.isRunningTests)
        AppReporting.startIfConfigured()
        XCTAssertFalse(SentrySDK.isEnabled, "the SDK is never started under tests")
        AppReporting.shared.report(BankError.retryable(code: "internal", message: "x"),
                                   context: ReportContext(screen: "home", action: nil, serverCode: "internal"))
    }

    func test_buildHasNoDSN_inThisConfiguration() {
        let dsn = AppReporting.configuredDSN() ?? ""
        XCTAssertTrue(dsn.trimmingCharacters(in: .whitespaces).isEmpty, "Debug builds never carry a DSN")
    }

    func test_environmentNames() {
        XCTAssertNil(SentryReporter.environmentName(.emulator))
        XCTAssertEqual(SentryReporter.environmentName(.stage), "stage")
        XCTAssertEqual(SentryReporter.environmentName(.production), "production")
    }

    func test_release() {
        XCTAssertEqual(SentryReporter.release(bundleId: "com.mcducklabs.mcduckbank", version: "1.2", build: "34"),
                       "com.mcducklabs.mcduckbank@1.2+34")
    }

    func test_options_areErrorsAndCrashesOnly() {
        let o = Options()
        SentryReporter.configure(o, environment: "stage", release: "com.example@1+1")
        XCTAssertEqual(o.environment, "stage")
        XCTAssertEqual(o.releaseName, "com.example@1+1")
        XCTAssertFalse(o.sendDefaultPii)
        XCTAssertTrue(o.enableCrashHandler)
        XCTAssertFalse(o.enableSwizzling)
        XCTAssertFalse(o.enableAutoBreadcrumbTracking)
        XCTAssertFalse(o.enableNetworkBreadcrumbs)
        XCTAssertEqual(o.maxBreadcrumbs, 0)
        XCTAssertFalse(o.enableNetworkTracking)
        XCTAssertFalse(o.enableCaptureFailedRequests)
        XCTAssertFalse(o.enableAutoPerformanceTracing)
        #if os(iOS)
        XCTAssertFalse(o.enableUserInteractionTracing)
        XCTAssertFalse(o.enableUIViewControllerTracing)
        XCTAssertFalse(o.attachScreenshot)
        XCTAssertFalse(o.attachViewHierarchy)
        XCTAssertEqual(o.sessionReplay.sessionSampleRate, 0)
        XCTAssertEqual(o.sessionReplay.onErrorSampleRate, 0)
        #endif
        XCTAssertFalse(o.enableFileIOTracing)
        XCTAssertFalse(o.enableCoreDataTracing)
        XCTAssertNil(o.tracesSampleRate)
        XCTAssertFalse(o.enableAutoSessionTracking)
        XCTAssertFalse(o.enableAppHangTracking)
        XCTAssertFalse(o.enableWatchdogTerminationTracking)
        XCTAssertFalse(o.enableSigtermReporting)
        XCTAssertFalse(o.enableMetricKit)
        XCTAssertFalse(o.sendClientReports)
        XCTAssertFalse(o.debug)
        XCTAssertNotNil(o.beforeSend)
        XCTAssertNil(o.dsn, "configure never sets a DSN")
    }

    func test_beforeSend_scrubsMessageExceptionsBreadcrumbsAndDropsUserAndRequest() {
        let event = Event(level: .error)
        event.message = SentryMessage(formatted: "Robin asked for $20.00: gift, robin@example.com")
        event.user = User(userId: "member-1")
        event.request = SentryRequest()
        event.serverName = "robins-laptop"
        let ex = Exception(value: "Balance -$5.00 for sam@example.com", type: "E")
        event.exceptions = [ex]
        let crumb = Breadcrumb(level: .info, category: "ui")
        crumb.message = "Tapped Pay $1,234.56"
        crumb.data = ["to": "sam@example.com", "n": 3]
        event.breadcrumbs = [crumb]
        event.tags = ["screen": "home"]
        event.extra = ["note": "Robin: hi", "count": 4]

        let out = SentryReporter.scrubbed(event)
        XCTAssertNil(out.user)
        XCTAssertNil(out.request)
        XCTAssertNil(out.serverName)
        let all = [out.message?.formatted, out.exceptions?.first?.value, out.breadcrumbs?.first?.message,
                   out.breadcrumbs?.first?.data?["to"] as? String, out.extra?["note"] as? String].compactMap { $0 }.joined(separator: "|")
        for secret in ["20.00", "gift", "robin@example.com", "sam@example.com", "5.00", "1,234.56", "hi"] {
            XCTAssertFalse(all.contains(secret), secret)
        }
        XCTAssertEqual(out.tags?["screen"], "home")
        XCTAssertEqual(out.extra?["count"] as? String, "[removed]", "non-text extras are dropped")
    }

    func test_malformedDSN_isAQuietNoOp() {
        for bad in ["https:", "https:/", "key@host", "https://host.invalid/1"] {
            XCTAssertFalse(AppReporting.shouldStart(dsn: bad, environment: .stage, underTests: false), bad)
        }
    }

    // MARK: paths and names in events

    func test_beforeSend_reducesEveryPathToItsLastComponent_andKeepsWhatSymbolicationNeeds() {
        let event = Event(level: .error)
        let meta = DebugMeta()
        meta.type = "macho"; meta.uuid = "1B2C3D4E-0000-0000-0000-000000000001"; meta.debugID = "1B2C3D4E-0000-0000-0000-000000000001"
        meta.codeFile = macPath; meta.name = macPath
        meta.imageAddress = "0x0000000104000000"; meta.imageVmAddress = "0x0000000100000000"; meta.imageSize = 4_096
        event.debugMeta = [meta]

        func frame() -> Frame {
            let f = Frame()
            f.package = macPath; f.fileName = "/Users/robin/Dev/x/File.swift"; f.module = "McDuckBank"
            f.function = "closure #1 in RootView.body.getter"
            f.instructionAddress = "0x0000000104001234"; f.imageAddress = "0x0000000104000000"; f.symbolAddress = "0x0000000104001000"
            f.lineNumber = 42; f.contextLine = "let robin = 1"; f.vars = ["name": "Robin"]
            return f
        }
        let thread = SentryThread(threadId: 1)
        thread.name = "com.apple.main-thread"
        thread.stacktrace = SentryStacktrace(frames: [frame()], registers: [:])
        event.threads = [thread]
        let ex = Exception(value: "Crashed in \(macPath)", type: "EXC_BAD_ACCESS")
        ex.module = macPath
        ex.stacktrace = SentryStacktrace(frames: [frame()], registers: [:])
        let mech = Mechanism(type: "mach")
        mech.data = ["relevant_address": "0x10", "image": macPath, "nested": ["p": "/Users/robin/a/b"]]
        mech.desc = "opened /Users/robin/x/y"
        mech.helpLink = "https://example.invalid/robin"
        ex.mechanism = mech
        event.exceptions = [ex]
        event.stacktrace = SentryStacktrace(frames: [frame()], registers: [:])
        event.context = ["device": ["name": "Robin's Mac", "model": "Mac14,2", "host": "robins-mac.local"],
                         "app": ["app_name": "McDuck Bank", "executable": macPath, "device_app_hash": "abc", "app_id": "u"]]
        event.modules = [macPath: "1.0"]
        event.serverName = "robins-mac.local"
        event.logger = "robin"

        let out = SentryReporter.scrubbed(event)
        // Nothing of the account name survives anywhere in the serialised event.
        let dump = "\(out.serialize())"
        for secret in ["robin", "Robin", "Downloads", "/Users", "robins-mac", "abc"] {
            XCTAssertFalse(dump.contains(secret), "\(secret) in \(dump)")
        }
        XCTAssertEqual(out.debugMeta?.first?.codeFile, "McDuck Bank")
        XCTAssertEqual(out.debugMeta?.first?.name, "McDuck Bank")
        XCTAssertEqual(out.debugMeta?.first?.uuid, "1B2C3D4E-0000-0000-0000-000000000001")
        XCTAssertEqual(out.debugMeta?.first?.debugID, "1B2C3D4E-0000-0000-0000-000000000001")
        XCTAssertEqual(out.debugMeta?.first?.imageAddress, "0x0000000104000000")
        XCTAssertEqual(out.debugMeta?.first?.imageVmAddress, "0x0000000100000000")
        XCTAssertEqual(out.debugMeta?.first?.imageSize, 4_096)
        for f in [out.threads?.first?.stacktrace?.frames.first, out.exceptions?.first?.stacktrace?.frames.first, out.stacktrace?.frames.first] {
            XCTAssertEqual(f?.package, "McDuck Bank")
            XCTAssertEqual(f?.fileName, "File.swift")
            XCTAssertEqual(f?.instructionAddress, "0x0000000104001234")
            XCTAssertEqual(f?.imageAddress, "0x0000000104000000")
            XCTAssertEqual(f?.symbolAddress, "0x0000000104001000")
            XCTAssertEqual(f?.function, "closure #1 in RootView.body.getter")
            XCTAssertEqual(f?.lineNumber?.intValue, 42)
            XCTAssertNil(f?.contextLine); XCTAssertNil(f?.vars)
        }
        XCTAssertEqual(out.exceptions?.first?.mechanism?.data?["relevant_address"] as? String, "0x10")
        XCTAssertEqual(out.context?["device"]?["model"] as? String, "Mac14,2")
        XCTAssertNil(out.context?["device"]?["name"])
        XCTAssertEqual(out.context?["app"]?["executable"] as? String, "McDuck Bank")
        XCTAssertNil(out.serverName)
        XCTAssertNil(out.logger)
    }

    // MARK: the forwarding reporter

    func test_shared_forwardsToWhateverIsInstalledNow() {
        let rec = AppRecordingReporter()
        let captured = AppReporting.shared          // what a singleton's init holds
        AppReporting.install(rec)
        defer { AppReporting.install(NoOpReporter()) }
        captured.report(BankError.retryable(code: "internal", message: "x"), context: ReportContext(screen: "push", action: "a", serverCode: nil))
        XCTAssertEqual(rec.count, 1)
    }

    // MARK: adapters report the raw error, once, and note what they throw

    private func ns(_ domain: String, _ code: Int, _ text: String = "") -> NSError {
        NSError(domain: domain, code: code, userInfo: text.isEmpty ? nil : [NSLocalizedDescriptionKey: text])
    }

    func test_calls_table() {
        let fn = FunctionsErrorDomain
        // (code, SDK or server text, reported?)
        let rows: [(FunctionsErrorCode, String, Bool)] = [
            (.internal, "INTERNAL", true), (.unknown, "UNKNOWN", true), (.unimplemented, "UNIMPLEMENTED", true),
            (.dataLoss, "DATA LOSS", true), (.resourceExhausted, "RESOURCE EXHAUSTED", true), (.outOfRange, "OUT OF RANGE", true),
            (.notFound, "NOT FOUND", true), (.failedPrecondition, "FAILED PRECONDITION", true), (.invalidArgument, "INVALID ARGUMENT", true),
            (.alreadyExists, "ALREADY EXISTS", true),
            (.notFound, "Request not found.", false), (.failedPrecondition, "Not enough available balance.", false),
            (.invalidArgument, "Amount must be positive.", false), (.alreadyExists, "Already decided.", false),
            (.outOfRange, "That month has not started.", false),
            (.unavailable, "UNAVAILABLE", false), (.deadlineExceeded, "DEADLINE EXCEEDED", false), (.aborted, "ABORTED", false),
            (.cancelled, "CANCELLED", false), (.permissionDenied, "Only a manager can do this.", false), (.unauthenticated, "UNAUTHENTICATED", false),
        ]
        for (i, row) in rows.enumerated() {
            let rec = AppRecordingReporter()
            let calls = FirebaseBankCalls(reporter: rec)
            let error = ns(fn, row.0.rawValue, row.1)
            let thrown = calls.failed(error, action: "table-\(i)")
            XCTAssertEqual(thrown, FirebaseBankCalls.map(error), "what the person sees is unchanged: \(row)")
            XCTAssertEqual(rec.count, row.2 ? 1 : 0, "\(row)")
            XCTAssertTrue(ReportedLedger.shared.consume(thrown), "the model is told it was judged: \(row)")
        }
    }

    func test_calls_malformedReply_urlTimeout_andForeignErrors() {
        let rec = AppRecordingReporter()
        let calls = FirebaseBankCalls(reporter: rec)
        _ = calls.failed(ns(FunctionsErrorDomain, FunctionsErrorCode.internal.rawValue, "Response was not a dictionary."), action: "shape")
        XCTAssertEqual(rec.count, 1)
        let thrown = calls.failed(ns(NSURLErrorDomain, NSURLErrorTimedOut), action: "timeout")
        XCTAssertEqual(rec.count, 1, "connectivity is not a fault")
        _ = ReportedLedger.shared.consume(thrown)
        _ = calls.failed(ns("SomeSDK", 3), action: "foreign")
        XCTAssertEqual(rec.count, 2)
    }

    func test_calls_reportOnlyDomainAndCode() {
        let rec = AppRecordingReporter()
        _ = FirebaseBankCalls(reporter: rec).failed(ns(FunctionsErrorDomain, FunctionsErrorCode.dataLoss.rawValue, "Robin $20.00 robin@example.com"), action: "text")
        XCTAssertEqual(rec.messages, ["calls/text com.firebase.functions 15"])
    }

    func test_reads_table() {
        let fs = FirestoreErrorDomain
        let rows: [(FirestoreErrorCode.Code, Bool)] = [
            (.internal, true), (.resourceExhausted, true), (.failedPrecondition, true), (.invalidArgument, true), (.unimplemented, true),
            (.dataLoss, true), (.unknown, true), (.notFound, true), (.outOfRange, true),
            (.unavailable, false), (.deadlineExceeded, false), (.aborted, false), (.cancelled, false),
            (.permissionDenied, false), (.unauthenticated, false),
        ]
        for (i, row) in rows.enumerated() {
            let rec = AppRecordingReporter()
            let reads = FirebaseBankReads(bankId: "bank-1", reporter: rec)
            let error = ns(fs, row.0.rawValue, "Missing permissions for accounts/uid-secret")
            let thrown = reads.failed(error, action: "table-\(i)")
            XCTAssertEqual(thrown, FirebaseBankReads.map(error))
            XCTAssertEqual(rec.count, row.1 ? 1 : 0, "\(row)")
            XCTAssertFalse(rec.messages.joined().contains("uid-secret"))
            XCTAssertTrue(ReportedLedger.shared.consume(thrown))
        }
    }

    func test_reads_internalIsNowSeenEvenThoughThePersonSeesUnavailable() {
        let rec = AppRecordingReporter()
        let thrown = FirebaseBankReads(bankId: "bank-1", reporter: rec).failed(ns(FirestoreErrorDomain, FirestoreErrorCode.internal.rawValue), action: "internal-probe")
        XCTAssertEqual(thrown, .retryable(code: "unavailable", message: "The bank could not be reached. Try again."))
        XCTAssertEqual(rec.messages, ["reads/internal-probe FIRFirestoreErrorDomain 13"])
        _ = ReportedLedger.shared.consume(thrown)
    }

    func test_auth_table() {
        let rows: [(String, Int, Bool)] = [
            (AuthErrorDomain, AuthErrorCode.internalError.rawValue, true), (AuthErrorDomain, AuthErrorCode.keychainError.rawValue, true),
            (AuthErrorDomain, 17061, false), ("org.openid.appauth.general", -5, false), ("org.openid.appauth.general", -3, false),
            ("org.openid.appauth.general", -6, true),
            (AuthErrorDomain, AuthErrorCode.networkError.rawValue, false), (AuthErrorDomain, AuthErrorCode.userDisabled.rawValue, false),
            (AuthErrorDomain, AuthErrorCode.userTokenExpired.rawValue, false), (AuthErrorDomain, AuthErrorCode.webContextCancelled.rawValue, false),
            (kGIDSignInErrorDomain, GIDSignInError.keychain.rawValue, true), (kGIDSignInErrorDomain, GIDSignInError.unknown.rawValue, true),
            (kGIDSignInErrorDomain, GIDSignInError.hasNoAuthInKeychain.rawValue, false),
            (NSURLErrorDomain, NSURLErrorTimedOut, false),
        ]
        for (i, row) in rows.enumerated() {
            let rec = AppRecordingReporter()
            let thrown = FirebaseAuthClient(reporter: rec).failed(ns(row.0, row.1, "robin@example.com"), action: "table-\(i)")
            XCTAssertEqual(rec.count, row.2 ? 1 : 0, "\(row)")
            XCTAssertFalse(rec.messages.joined().contains("robin"))
            if let bank = thrown as? BankError { _ = ReportedLedger.shared.consume(bank) }
        }
        let rec = AppRecordingReporter()
        let auth = FirebaseAuthClient(reporter: rec)
        XCTAssertTrue(auth.failed(SignInCancelled(), action: "cancel") is SignInCancelled)
        XCTAssertEqual(auth.failed(BankError.offline, action: "bank") as? BankError, .offline)
        XCTAssertEqual(rec.count, 0)
    }

    // MARK: round 2

    private let leak = "/accounts/member-1: Robin owes $5.00 to sam@example.com"

    func test_everyTextFieldIsPathReducedAndScrubbed() {
        let event = Event(level: .error)
        event.message = SentryMessage(formatted: leak)
        event.transaction = leak
        event.tags = ["k": leak]
        event.extra = ["k": leak]
        let crumb = Breadcrumb(level: .error, category: "c")
        crumb.message = leak; crumb.data = ["k": leak, "n": ["k": leak]]
        event.breadcrumbs = [crumb]
        let ex = Exception(value: leak, type: "T")
        ex.module = leak
        let mech = Mechanism(type: "m"); mech.desc = leak; mech.data = ["k": leak]
        ex.mechanism = mech
        event.exceptions = [ex]
        let thread = SentryThread(threadId: 1); thread.name = leak
        event.threads = [thread]
        event.context = ["app": ["k": leak], "device": ["k": ["deep": leak]]]
        event.modules = [leak: leak]
        let dump = "\(SentryReporter.scrubbed(event).serialize())"
        for secret in ["5.00", "sam@example.com", "Robin", "owes", "/accounts"] {
            XCTAssertFalse(dump.contains(secret), "\(secret) in \(dump)")
        }
    }

    func test_deviceStore_table() {
        let fs = FirestoreErrorDomain
        let rows: [(FirestoreErrorCode.Code, Bool)] = [
            (.internal, true), (.unknown, true), (.failedPrecondition, true),
            (.unavailable, false), (.permissionDenied, false), (.unauthenticated, false), (.deadlineExceeded, false),
        ]
        for (i, row) in rows.enumerated() {
            let rec = AppRecordingReporter()
            let store = FirebaseDeviceStore(reporter: rec)
            let thrown = store.failed(ns(fs, row.0.rawValue, "robin@example.com"), action: "table-\(i)")
            XCTAssertEqual(rec.count, row.1 ? 1 : 0, "\(row)")
            XCTAssertFalse(rec.messages.joined().contains("robin"))
            if row.0 == .unavailable { XCTAssertEqual(thrown, .offline) }
            XCTAssertTrue(ReportedLedger.shared.consume(thrown))
        }
    }
}

final class AppRecordingReporter: ErrorReporting, @unchecked Sendable {
    private let lock = NSLock()
    private var events: [String] = []
    var count: Int { lock.withLock { events.count } }
    var messages: [String] { lock.withLock { events } }
    func report(_ error: Error, context: ReportContext) {
        let e = ReportPolicy.event(for: error, context: context)
        lock.withLock { events.append(e.message) }
    }
}