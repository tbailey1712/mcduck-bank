import Foundation
import Observation

/// What the system says about notifications for this app.
public enum NotificationPermission: Equatable, Sendable { case notAsked, allowed, denied }

public protocol NotificationStatus: Sendable {
    func current() async -> NotificationPermission
}

/// What the notifications row offers the person.
public enum NotificationAction: Equatable, Sendable {
    /// Not asked yet: "Turn on" shows the system prompt.
    case turnOn
    /// The person said no in the system prompt: only the system's Settings can change it.
    case openSettings

    public var title: String { self == .turnOn ? "Turn on" : "Open Settings" }
    public var hint: String? {
        self == .openSettings ? "Notifications are off for McDuck Bank. Turn them on in Settings." : nil
    }
}

/// What `ProfileModel` needs from `Session`, so a test can count calls.
@MainActor
public protocol SigningOut: AnyObject {
    func signOut(before: @escaping () async -> Void) async
}
extension Session: SigningOut {}

/// Version, build and environment, injected so the model is testable.
public struct AppInfo: Equatable, Sendable {
    public let version: String?
    public let build: String?
    public let environmentName: String?
    public init(version: String?, build: String?, environmentName: String?) {
        self.version = version; self.build = build; self.environmentName = environmentName
    }
    public init(infoDictionary: [String: Any]?, environmentName: String?) {
        self.init(version: infoDictionary?["CFBundleShortVersionString"] as? String,
                  build: infoDictionary?["CFBundleVersion"] as? String, environmentName: environmentName)
    }
    /// "1.0 (14)"; just the version when there is no build, "Unknown" when the bundle says neither.
    public var versionText: String {
        switch (version?.nonEmpty, build?.nonEmpty) {
        case let (v?, b?): return "\(v) (\(b))"
        case let (v?, nil): return v
        case let (nil, b?): return "build \(b)"
        case (nil, nil): return "Unknown"
        }
    }
    /// "Emulator" or "Stage"; nil for production, so a tester can tell builds apart.
    public var environmentText: String? { environmentName?.nonEmpty }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

/// The member Profile: name and email, the bank's rate, notification status, version, and Sign out.
/// Only the rate depends on the bank listener; everything else, Sign out included, works when it fails.
@MainActor
@Observable
public final class ProfileModel {
    public private(set) var bank: Loadable<Bank> = .loading
    public private(set) var notification: NotificationPermission = .notAsked
    public private(set) var isSigningOut = false

    public private(set) var identity: Identity
    public let info: AppInfo
    @ObservationIgnored private let reads: BankReading
    @ObservationIgnored private let session: SigningOut
    @ObservationIgnored private let notifications: NotificationStatus
    @ObservationIgnored private let cleanup: () async -> Void
    @ObservationIgnored private let enableNotifications: () async -> Void
    @ObservationIgnored private var listener: Listening?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var started = false
    @ObservationIgnored private let failures: FailureReporter

    public init(identity: Identity, reads: BankReading, session: SigningOut, notifications: NotificationStatus,
                info: AppInfo, cleanup: @escaping () async -> Void = {},
                enableNotifications: @escaping () async -> Void = {}, reporter: ErrorReporting = NoOpReporter()) {
        self.failures = FailureReporter(screen: "profile", reporter: reporter)
        self.identity = identity; self.reads = reads; self.session = session
        self.notifications = notifications; self.info = info; self.cleanup = cleanup
        self.enableNotifications = enableNotifications
    }

    /// The session refreshed the identity (name or email changed) while the screen is open.
    public func updateIdentity(_ new: Identity) { identity = new }

    public var name: String { identity.displayName }
    public var email: String { identity.email }
    public var versionText: String { info.versionText }
    public var environmentText: String? { info.environmentText }

    /// "2.00% a year, paid monthly", or nil until the bank has loaded.
    public var rateText: String? {
        if case .loaded(let b) = bank { return Money.formatPercent(b.ratePercent) + " a year, paid monthly" }
        return nil
    }

    public var notificationText: String {
        switch notification {
        case .notAsked: "Not set up"
        case .allowed: "On"
        case .denied: "Off in Settings"
        }
    }

    /// "Turn on" when notifications were never asked about, a pointer to Settings when refused, nothing when on.
    public var notificationAction: NotificationAction? {
        switch notification {
        case .notAsked: .turnOn
        case .denied: .openSettings
        case .allowed: nil
        }
    }

    public var canSignOut: Bool { !isSigningOut }

    public func start() {
        guard !started else { return }
        started = true
        generation += 1
        let gen = generation
        listener = reads.bank { [weak self] value in
            MainActor.assumeIsolated { guard let self, self.live(gen) else { return }; self.failures.failed(value, action: "bank"); self.bank = value }
        }
    }

    public func stop() {
        guard started else { return }
        started = false
        generation += 1
        listener?.stop()
        listener = nil
    }

    /// Starts the bank listener again from the loading state (after an error).
    public func retry() {
        stop()
        bank = .loading
        start()
    }

    public func refreshNotifications() async {
        let gen = generation
        let value = await notifications.current()
        guard gen == generation else { return }
        notification = value
    }

    /// "Turn on": the system prompt, then the status is read again.
    public func turnOnNotifications() async {
        await enableNotifications()
        await refreshNotifications()
    }

    /// Asks for confirmation elsewhere; this runs the sign-out. A second call while one runs does nothing.
    public func signOut() async {
        guard !isSigningOut else { return }
        isSigningOut = true
        stop()
        await session.signOut(before: cleanup)
        isSigningOut = false
    }

    private func live(_ gen: Int) -> Bool { gen == generation && started }
}
