import XCTest
import Sentry
import BankCore
@testable import McDuckBank

/// The Sentry adapter's pure decisions. Nothing here starts the SDK or uses a DSN.
final class ErrorReportingAppTests: XCTestCase {
    func test_noDSN_neverStarts_inAnyEnvironment() {
        for env in [AppEnvironment.emulator, .stage, .production] {
            for dsn in [nil, "", "  ", "$(SENTRY_DSN_STAGE)"] as [String?] {
                XCTAssertFalse(AppReporting.shouldStart(dsn: dsn, environment: env, underTests: false), "\(env) \(String(describing: dsn))")
            }
        }
    }

    func test_emulator_andTests_neverStart_evenWithAValue() {
        XCTAssertFalse(AppReporting.shouldStart(dsn: "not-a-real-dsn", environment: .emulator, underTests: false))
        XCTAssertFalse(AppReporting.shouldStart(dsn: "not-a-real-dsn", environment: .stage, underTests: true))
        XCTAssertTrue(AppReporting.shouldStart(dsn: "not-a-real-dsn", environment: .stage, underTests: false))
        XCTAssertTrue(AppReporting.shouldStart(dsn: "not-a-real-dsn", environment: .production, underTests: false))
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
}
