import Foundation
import Network

/// Tells the app when the connection comes (back), signed in or not. It decides nothing about the bank: signed in, the caller
/// asks the session to verify, and the session does nothing unless it is unverified; either way an unconfirmed removal of
/// this device's push token is tried again.
@MainActor
final class ConnectivityWatcher {
    private var monitor: NWPathMonitor?
    private var signedIn = false

    /// A path that can carry traffic.
    nonisolated static func isUsable(_ status: NWPath.Status) -> Bool { status == .satisfied }

    /// Starts watching. A second call while running does nothing, unless somebody signed in or out since: then watching starts
    /// again, so the new situation hears of a connection that is already there. `onSatisfied` runs on the main actor whenever the path is
    /// satisfied: when watching starts, and again each time it changes back to satisfied.
    func start(signedIn: Bool, onSatisfied: @escaping @MainActor () -> Void) {
        guard monitor == nil || signedIn != self.signedIn else { return }
        stop()
        self.signedIn = signedIn
        let m = NWPathMonitor()
        var wasUsable = false
        m.pathUpdateHandler = { path in
            let usable = Self.isUsable(path.status)
            defer { wasUsable = usable }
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
