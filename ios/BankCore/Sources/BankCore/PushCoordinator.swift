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
    @ObservationIgnored private let tokens: PushTokenControl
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
    /// The one token delete that is running. A sign-in waits for it, so a new person's token can never be the one it deletes.
    @ObservationIgnored private var deletion: Task<Bool, Never>?
    /// Bumped each time a sign-out marks its delete unconfirmed: only an answer to that mark, or a later one, may clear it.
    @ObservationIgnored private var unconfirmedMark = 0
    @ObservationIgnored private let failures: FailureReporter

    public init(system: NotificationSystem, memory: PromptMemory, tokens: PushTokenControl,
                makeRegistrar: @escaping (Identity) -> DeviceRegistering, reporter: ErrorReporting = NoOpReporter()) {
        self.failures = FailureReporter(screen: "push", reporter: reporter)
        self.system = system; self.memory = memory; self.tokens = tokens; self.makeRegistrar = makeRegistrar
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
        await settleStaleToken()
        let status = await system.current()
        guard e == epoch else { return }
        switch status {
        case .allowed:
            await requestToken(e)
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
        guard let registrar, identity != nil else {
            // No identity: a launch that ended in `.failed` (or a second sign-out) while a Firebase user is still signed in.
            // The device document needs the bank id, which is not known here; invalidating the token is enough (the server
            // drops a document whose token FCM reports as unregistered). Remembered until it confirms.
            epoch += 1
            token = nil
            writtenToken = nil
            let mark = markUnconfirmed()
            if await deleteToken().value { confirm(mark) }
            return
        }
        self.registrar = nil   // from here a late token is not written, a late tap not routed
        self.identity = nil
        epoch += 1             // and a slow answer from the sign-in that is ending is dropped
        token = nil            // this token belongs to the person leaving
        writtenToken = nil
        // Remembered until the delete confirms: an abandoned or failed delete leaves a document whose token may still be live.
        let mark = markUnconfirmed()
        // The token is invalidated alongside the delete (not after it), so a delete that hangs cannot keep it alive.
        let invalidated = deleteToken()
        if (try? await registrar.unregister()) != nil { confirm(mark) }
        _ = await invalidated.value
    }

    /// After the sign-out: nobody is signed in.
    public func signedOut() {
        // Still registered: the app ended this session itself (registration closed, the person removed), so no `cleanup()` ran.
        // The token is marked for deletion and deleted now; the next sign-in waits for it, so it cannot be the one deleted.
        if registrar != nil {
            token = nil
            let mark = markUnconfirmed()
            let job = deleteToken()
            Task { @MainActor in if await job.value { confirm(mark) } }
        }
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

    /// Call at launch and when the app comes to the foreground. Signed in: writes the token again if the last write failed.
    /// Nobody signed in: only an unconfirmed delete is tried again; nothing is registered.
    public func retryRegistration() async {
        guard identity != nil else { await settleSignedOut(); return }
        let e = epoch
        await settleStaleToken()
        // Notifications may have been turned on in the system's Settings while the app was away.
        if await system.current() == .allowed, e == epoch { await requestToken(e) }
        if token != writtenToken { await writeToken(e) }
    }

    /// The network came back: try an unconfirmed delete again at once. Nothing to do otherwise.
    public func connectionReturned() async {
        guard memory.deleteUnconfirmed else { return }
        await retryRegistration()
    }

    /// The last person's token may still be live: notifications for them can arrive until this succeeds, so those go as well.
    private func settleSignedOut() async {
        guard memory.deleteUnconfirmed else { return }
        await settleStaleToken()
        if !memory.deleteUnconfirmed, identity == nil { system.clearDelivered() }
    }

    /// After an unconfirmed delete the token held may still belong to the previous person: invalidate it before any registration.
    /// Waits for a delete that is already running, whoever started it. If that one fails it is tried once more: it may have
    /// started before the connection came back.
    private func settleStaleToken() async {
        guard memory.deleteUnconfirmed || deletion != nil else { return }
        token = nil
        writtenToken = nil
        let joined = deletion != nil
        let mark = unconfirmedMark
        if await deleteToken().value { confirm(mark); return }
        guard joined, memory.deleteUnconfirmed else { return }
        let again = unconfirmedMark
        if await deleteToken().value { confirm(again) }
    }

    private func deleteToken() -> Task<Bool, Never> {
        if let deletion { return deletion }
        let tokens = self.tokens
        let job = Task { @MainActor in
            let done = (try? await tokens.deleteToken()) != nil
            deletion = nil
            return done
        }
        deletion = job
        return job
    }

    private func markUnconfirmed() -> Int {
        unconfirmedMark += 1
        memory.setDeleteUnconfirmed(true)
        return unconfirmedMark
    }

    private func confirm(_ mark: Int) {
        if mark == unconfirmedMark { memory.setDeleteUnconfirmed(false) }
    }

    /// Asks the system for a push token and takes the one the push service has. No token is a quiet state.
    private func requestToken(_ e: Int) async {
        await system.registerForRemoteNotifications()
        guard e == epoch else { return }
        if let fresh = try? await tokens.currentToken(), !fresh.isEmpty, e == epoch {
            if fresh != token { token = fresh; writtenToken = nil }
        }
        if token != writtenToken { await writeToken(e) }
    }

    private func writeToken(_ e: Int) async {
        guard let registrar, let token, e == epoch, !memory.deleteUnconfirmed, deletion == nil else { return }
        do {
            try await registrar.register(token: token)
            if e == epoch { writtenToken = token }
        } catch {
            failures.failed(error, action: "registerToken")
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

    /// The route to follow now: the pending one, unless a sending sheet is open. Then it is held (still pending) and
    /// follows once the sheet has been closed through its own close path; a sign-out drops it (`signedOut`).
    @MainActor public func routeToFollow(gate: SheetGate) -> PushRoute? {
        gate.mayFollowRoute ? pendingRoute : nil
    }

    private static func route(_ data: [String: String], _ identity: Identity) -> PushRoute? {
        let route = PushRoute.from(data: data, role: identity.role)
        return route == .none ? nil : route
    }
}
