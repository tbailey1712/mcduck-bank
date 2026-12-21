import Foundation
import BankCore
import Sentry

/// Errors and crashes to Sentry, and nothing else. The only file that uses the Sentry SDK.
///
/// Rules: no personal data (names, emails, uids, amounts, descriptions, ids, tokens), no automatic breadcrumbs, no
/// performance data, no screenshots, no user. `beforeSend` scrubs whatever is left as a last line of defence.
struct SentryReporter: ErrorReporting {
    /// `<bundle id>@<version>+<build>`
    static func release(bundleId: String, version: String, build: String) -> String { "\(bundleId)@\(version)+\(build)" }

    /// The Sentry environment name: `stage` or `production`. nil for the emulator, which never reports.
    static func environmentName(_ environment: AppEnvironment) -> String? {
        switch environment {
        case .emulator: nil
        case .stage: "stage"
        case .production: "production"
        }
    }

    /// Everything except the DSN, as a pure function of its inputs (so it is tested without starting the SDK).
    static func configure(_ options: Options, environment: String, release: String) {
        options.environment = environment
        options.releaseName = release
        options.debug = false
        options.sendDefaultPii = false
        options.sampleRate = 1
        options.attachStacktrace = true
        // Crashes stay on.
        options.enableCrashHandler = true
        // Everything else the SDK does by default is off: errors and crashes only.
        options.enableSwizzling = false                 // the base of automatic breadcrumbs, network and UI tracking
        options.enableAutoBreadcrumbTracking = false
        options.enableNetworkBreadcrumbs = false
        options.maxBreadcrumbs = 0
        options.enableNetworkTracking = false
        options.enableCaptureFailedRequests = false     // would put request URLs (with ids) in events
        options.enableFileIOTracing = false
        options.enableCoreDataTracing = false
        #if os(iOS)   // these exist only in the iOS build of the SDK
        options.enableUserInteractionTracing = false
        options.enableUIViewControllerTracing = false
        options.enablePreWarmedAppStartTracing = false
        options.attachScreenshot = false
        options.attachViewHierarchy = false
        options.reportAccessibilityIdentifier = false
        options.sessionReplay.sessionSampleRate = 0
        options.sessionReplay.onErrorSampleRate = 0
        options.enableReportNonFullyBlockingAppHangs = false
        #endif
        options.enableAutoPerformanceTracing = false
        options.enableTimeToFullDisplayTracing = false
        options.tracesSampleRate = nil                  // no performance tracing
        options.enableAutoSessionTracking = false       // no release-health sessions
        options.enableAppHangTracking = false
        options.enableWatchdogTerminationTracking = false
        options.enableSigtermReporting = false
        options.enableMetricKit = false
        options.enableMetricKitRawPayload = false
        options.sendClientReports = false
        options.enableSpotlight = false
        options.experimental.enableLogs = false
        options.beforeSend = { scrubbed($0) }
        options.beforeBreadcrumb = { crumb in scrub(crumb); return crumb }
    }

    /// Runs on every event before it leaves the device. Dropped: user, request, host and server names, device names and
    /// per-device ids. Every file path is reduced to its last component (the person's Mac account name is part of a path
    /// under their home folder), every text is scrubbed. Kept, so symbolication still works: image UUIDs, addresses, sizes,
    /// function and module names, line numbers.
    ///
    /// Path-bearing fields of the 8.58.4 event model, all covered: `debugMeta[].codeFile` and `.name`, every frame's
    /// `package`, `fileName` and `module` (in `threads[].stacktrace`, `exceptions[].stacktrace` and `stacktrace`), exception
    /// `value` and `module`, mechanism `data` and `desc`, thread `name`, `context` (all strings; host and device names and
    /// ids removed), `modules` keys, `extra`, `tags`, `transaction`, breadcrumb `message` and `data`, `message`.
    /// Confirmed to carry no path or name: `debugMeta[].uuid/debugID/type/imageAddress/imageSize/imageVmAddress` (hex and
    /// numbers), frame addresses and `function`, `eventId`, `timestamp`, `platform`, `level`, `releaseName` and `environment`
    /// (set by `configure` from the bundle id and version), `dist`, `sdk` (SDK name and version), `fingerprint` (the fixed
    /// message). `serverName`, `user` and `request` are set to nil. The SDK's device context holds model, architecture,
    /// memory, locale and screen size, no device name (SentryCrashWrapper.enrichScopeWithDeviceData).
    @discardableResult
    static func scrubbed(_ event: Event) -> Event {
        event.user = nil
        event.request = nil
        event.serverName = nil
        if let m = event.message { event.message = SentryMessage(formatted: ReportPolicy.scrub(m.formatted)) }
        event.transaction = event.transaction.map(ReportPolicy.scrubField)
        event.logger = nil
        for e in event.exceptions ?? [] {
            e.value = ReportPolicy.scrubField(e.value)
            e.module = e.module.map(ReportPolicy.scrubField)
            if let m = e.mechanism {
                m.desc = m.desc.map(ReportPolicy.scrubField)
                m.helpLink = nil
                m.data = m.data.map(ReportPolicy.scrubValues)
            }
            scrub(e.stacktrace)
        }
        for t in event.threads ?? [] {
            t.name = t.name.map(ReportPolicy.scrubField)
            scrub(t.stacktrace)
        }
        scrub(event.stacktrace)
        for d in event.debugMeta ?? [] {
            d.codeFile = d.codeFile.map(ReportPolicy.lastPathComponent)
            d.name = d.name.map(ReportPolicy.lastPathComponent)
        }
        if let modules = event.modules {
            event.modules = Dictionary(modules.map { (ReportPolicy.lastPathComponent($0.key), ReportPolicy.scrubField($0.value)) },
                                       uniquingKeysWith: { a, _ in a })
        }
        if let context = event.context { event.context = ReportPolicy.scrubContexts(context.mapValues { $0 as [String: Any] }) }
        for b in event.breadcrumbs ?? [] { scrub(b) }
        if let tags = event.tags { event.tags = tags.mapValues(ReportPolicy.scrubField) }
        if let extra = event.extra { event.extra = extra.mapValues { ($0 as? String).map(ReportPolicy.scrubField) ?? "[removed]" } }
        return event
    }

    private static func scrub(_ stack: SentryStacktrace?) {
        for f in stack?.frames ?? [] {
            f.package = f.package.map(ReportPolicy.lastPathComponent)
            f.fileName = f.fileName.map(ReportPolicy.lastPathComponent)
            f.module = f.module.map(ReportPolicy.scrubField)
            f.contextLine = nil; f.preContext = nil; f.postContext = nil; f.vars = nil
        }
    }

    private static func scrub(_ crumb: Breadcrumb) {
        crumb.message = crumb.message.map(ReportPolicy.scrubField)
        if let data = crumb.data { crumb.data = ReportPolicy.scrubValues(data) }
    }

    /// Starts the SDK. Callers check `ReportingStart.shouldStart` first.
    static func start(dsn: String, environment: String, release: String) {
        SentrySDK.start { options in
            options.dsn = dsn.trimmingCharacters(in: .whitespacesAndNewlines)
            configure(options, environment: environment, release: release)
        }
    }

    /// Cost: `SentrySDK.capture` takes the current thread's stack and writes the envelope to disk before it returns, a few
    /// milliseconds. It runs on a utility queue so the screen that failed never waits for it. (The stack of that queue
    /// says nothing about the failure; the message, tags and fingerprint do.)
    private static let queue = DispatchQueue(label: "com.mcducklabs.mcduckbank.reporting", qos: .utility)

    func report(_ error: Error, context: ReportContext) {
        let event = ReportPolicy.event(for: error, context: context)
        Self.queue.async {
            guard SentrySDK.isEnabled else { return }
            SentrySDK.capture(message: event.message) { scope in
                scope.setLevel(.error)
                scope.setTags(event.tags)
                scope.setFingerprint([event.message])
            }
        }
    }
}

/// The reporter the app hands to its screens: a no-op unless a DSN is configured in a stage or production build.
enum AppReporting {
    private static let state = Box()
    private final class Box: @unchecked Sendable {
        let lock = NSLock()
        var reporter: ErrorReporting = NoOpReporter()
    }

    /// Always the same value, and it looks up the real reporter at each call: whoever captured it before
    /// `startIfConfigured` ran (a singleton's init) still reports once the SDK has started.
    static let shared: ErrorReporting = Forwarding()

    private struct Forwarding: ErrorReporting {
        func report(_ error: Error, context: ReportContext) {
            let reporter = AppReporting.state.lock.withLock { AppReporting.state.reporter }
            reporter.report(error, context: context)
        }
    }

    /// Tests only: what `shared` forwards to (the real one is installed by `startIfConfigured`).
    static func install(_ reporter: ErrorReporting) { state.lock.withLock { state.reporter = reporter } }

    /// The DSN of this build (empty when none was configured), from the Info.plist key `SentryDSN`.
    static func configuredDSN(_ bundle: Bundle = .main) -> String? { bundle.object(forInfoDictionaryKey: "SentryDSN") as? String }

    static var isRunningTests: Bool { NSClassFromString("XCTestCase") != nil }

    /// Pure: whether to start, given the build's DSN and where it runs.
    static func shouldStart(dsn: String?, environment: AppEnvironment, underTests: Bool) -> Bool {
        !underTests && ReportingStart.shouldStart(dsn: dsn, isEmulator: environment == .emulator)
    }

    /// Called once, first thing at launch. Does nothing at all (does not touch the SDK) without a DSN, in the
    /// emulator environment, or under tests.
    static func startIfConfigured(bundle: Bundle = .main, environment: AppEnvironment = .current) {
        let dsn = configuredDSN(bundle)
        guard shouldStart(dsn: dsn, environment: environment, underTests: isRunningTests),
              let dsn, let name = SentryReporter.environmentName(environment) else { return }
        let info = bundle.infoDictionary ?? [:]
        let release = SentryReporter.release(bundleId: bundle.bundleIdentifier ?? "unknown",
                                             version: info["CFBundleShortVersionString"] as? String ?? "0",
                                             build: info["CFBundleVersion"] as? String ?? "0")
        SentryReporter.start(dsn: dsn, environment: name, release: release)
        state.lock.withLock { state.reporter = SentryReporter() }
    }
}
