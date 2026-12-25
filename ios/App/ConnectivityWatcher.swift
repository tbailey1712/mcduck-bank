import Foundation
import Network

/// Tells the app when the connection comes (back), signed in or not. It decides nothing about the bank: signed in, the caller
/// asks the session to verify, and the session does nothing unless it is unverified; either way an unconfirmed removal of
/// this device's push token is tried again.
@MainActor
final class ConnectivityWatcher {
    private var monitor: NWPathMonitor?
    private var signedIn = false
    private let onUsable: @MainActor (Bool) -> Void
    private let onSatisfied: @MainActor () -> Void

    /// The watcher is made once, by the app, and lives as long as it does; no window owns it. `onUsable` runs on the main actor with
    /// every report of whether the path can carry traffic (when watching starts, then on each change). `onSatisfied` runs whenever the
    /// path is satisfied: when watching starts, and again each time it changes back to satisfied.
    init(onUsable: @escaping @MainActor (Bool) -> Void, onSatisfied: @escaping @MainActor () -> Void) {
        self.onUsable = onUsable
        self.onSatisfied = onSatisfied
    }

    /// A path that can carry traffic.
    nonisolated static func isUsable(_ status: NWPath.Status) -> Bool { status == .satisfied }

    /// Starts watching. A second call while running does nothing, unless somebody signed in or out since: then watching starts
    /// again, so the new situation hears of a connection that is already there. Any window may call it; only the first call, or a
    /// change of `signedIn`, has an effect.
    func start(signedIn: Bool) {
        guard monitor == nil || signedIn != self.signedIn else { return }
        stop()
        self.signedIn = signedIn
        let m = NWPathMonitor()
        var wasUsable = false
        let onUsable = self.onUsable, onSatisfied = self.onSatisfied
        m.pathUpdateHandler = { path in
            let usable = Self.isUsable(path.status)
            defer { wasUsable = usable }
            Task { @MainActor in onUsable(usable) }
            guard usable, !wasUsable else { return }
            Task { @MainActor in onSatisfied() }
        }
        m.start(queue: DispatchQueue(label: "com.mcducklabs.mcduckbank.connectivity"))
        monitor = m
    }

    func stop() {
        monitor?.cancel()
        monitor = nil
    }
}
