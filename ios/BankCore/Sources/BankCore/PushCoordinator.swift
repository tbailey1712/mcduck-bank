import Foundation
import Observation

/// Notification permission, the device's push token, and tapped notifications.
///
/// Nothing here shows an error: no token (an unsigned build, no network, permission refused) is a normal, quiet state.
@MainActor
@Observable
public final class PushCoordinator {
    /// True while the "Stay in the loop" screen is up.
    public private(set) var showsPrePrompt = false
    /// The destination of a tapped notification, until the screen has used it (`consumeRoute`).
    public private(set) var pendingRoute: PushRoute?
    /// Always nil: a failed write is retried and never shown. Kept so tests can say "no error".
    public private(set) var registrationProblem: BankError?

    @ObservationIgnored private let system: NotificationSystem
    @ObservationIgnored private let memory: PromptMemory
    @ObservationIgnored private let makeRegistrar: (Identity) -> DeviceRegistering
    @ObservationIgnored private var identity: Identity?
    @ObservationIgnored private var registrar: DeviceRegistering?
    @ObservationIgnored private var token: String?
    @ObservationIgnored private var writtenToken: String?
    /// A tap that arrived before the launch finished signing in; used once, or dropped.
    @ObservationIgnored private var queuedTap: [String: String]?
    @ObservationIgnored private var awaitingLaunch = true
    /// Bumped by every sign-in and sign-out so a slow answer from an earlier one is dropped.
    @ObservationIgnored private var epoch = 0

    public init(system: NotificationSystem, memory: PromptMemory, makeRegistrar: @escaping (Identity) -> DeviceRegistering) {
        self.system = system; self.memory = memory; self.makeRegistrar = makeRegistrar
    }

    // MARK: sign-in and sign-out

    public func signedIn(_ new: Identity) async {
        epoch += 1
        let e = epoch
        identity = new
        registrar = makeRegistrar(new)
        writtenToken = nil
        awaitingLaunch = false
        if let tap = queuedTap {
            queuedTap = nil
            pendingRoute = Self.route(tap, new)
        }
        let status = await system.current()
        guard e == epoch else { return }
        switch status {
        case .allowed:
            await system.registerForRemoteNotifications()
            await writeToken(e)
        case .notAsked:
            if !memory.wasOffered {
                memory.markOffered()
                showsPrePrompt = true
            }
        case .denied:
            break
        }
    }

    /// The device row is deleted while still signed in; the caller (`Session.signOut(before:)`) bounds the time and signs out after.
    public func cleanup() async {
        guard let registrar, identity != nil else { return }
        self.registrar = nil   // from here a late token is not written
        self.identity = nil
        writtenToken = nil
        try? await registrar.unregister()
    }

    /// After the sign-out: nobody is signed in.
    public func signedOut() {
        epoch += 1
        identity = nil
        registrar = nil
        writtenToken = nil
        showsPrePrompt = false
        pendingRoute = nil
        queuedTap = nil
        awaitingLaunch = false
    }

    /// The launch ended with nobody signed in: a tap that opened the app is dropped.
    public func launchEndedSignedOut() {
        queuedTap = nil
        awaitingLaunch = false
    }

    // MARK: permission

    /// "Allow notifications" on the pre-prompt screen.
    public func allow() async {
        showsPrePrompt = false
        await turnOn()
    }

    /// "Not now": the prompt is not shown again; Profile still offers "Turn on".
    public func notNow() { showsPrePrompt = false }

    /// The system prompt (or nothing, when the system already answered), then a token request when allowed.
    public func turnOn() async {
        memory.markOffered()
        switch await system.current() {
        case .allowed:
            await system.registerForRemoteNotifications()
        case .notAsked:
            if await system.requestAuthorization() { await system.registerForRemoteNotifications() }
        case .denied:
            break
        }
    }

    // MARK: token

    /// The push service gave this device a token (the first one, or a new one).
    public func tokenReceived(_ new: String) async {
        token = new
        writtenToken = nil
        await writeToken(epoch)
    }

    /// Writes the token again if the last write failed. Call when the app comes to the foreground.
    public func retryRegistration() async {
        guard token != writtenToken else { return }
        await writeToken(epoch)
    }

    private func writeToken(_ e: Int) async {
        guard let registrar, let token, e == epoch else { return }
        do {
            try await registrar.register(token: token)
            if e == epoch { writtenToken = token }
        } catch {
            // Quiet: tried again on the next foreground or token.
        }
    }

    // MARK: taps

    public func received(tap data: [String: String]) {
        if let identity {
            pendingRoute = Self.route(data, identity)
        } else if awaitingLaunch {
            queuedTap = data
        }
    }

    public func consumeRoute() { pendingRoute = nil }

    private static func route(_ data: [String: String], _ identity: Identity) -> PushRoute? {
        let route = PushRoute.from(data: data, role: identity.role)
        return route == .none ? nil : route
    }
}
