import Foundation
import Network

/// Tells the app when the connection comes (back). Runs only while someone is signed in. It decides nothing about the
/// bank: the caller asks the session to verify, and the session does nothing unless it is unverified.
@MainActor
final class ConnectivityWatcher {
    private var monitor: NWPathMonitor?

    /// A path that can carry traffic.
    nonisolated static func isUsable(_ status: NWPath.Status) -> Bool { status == .satisfied }

    /// Starts watching (a second call while running does nothing). `onSatisfied` runs on the main actor whenever the path is
    /// satisfied: when watching starts, and again each time it changes back to satisfied.
    func start(onSatisfied: @escaping @MainActor () -> Void) {
        guard monitor == nil else { return }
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
