import Foundation
import Observation

/// The state behind the quiet "Offline, showing saved figures" line. One instance serves every window.
///
/// The line is wanted while the device has no connection or the session is unverified (opened on the saved identity). It
/// appears only after a short delay, so a normal launch, where both are true for a moment, shows no flash; it goes away at once.
/// `recoveries` rises each time the wanted state ends, which is the signal for reading again whatever failed while offline:
/// the connection and the verification arriving together are one recovery.
@MainActor
@Observable
public final class OfflineNotice {
    public static let offlineText = "Offline, showing saved figures"
    public static let unreachableText = "Can't reach the bank, showing saved figures"
    /// The wording follows the state: no connection says offline; a connection with an unverified session says the bank cannot be reached.
    public var text: String { deviceOnline ? Self.unreachableText : Self.offlineText }

    public private(set) var isShown = false
    public private(set) var recoveries = 0

    private var deviceOnline = true
    @ObservationIgnored private var sessionUnverified = false
    @ObservationIgnored private let delay: Duration
    @ObservationIgnored private let pause: @Sendable (Duration) async -> Void
    @ObservationIgnored private var pending: Task<Void, Never>?

    public init(delay: Duration = .seconds(1), pause: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }) {
        self.delay = delay
        self.pause = pause
    }

    private var wanted: Bool { !deviceOnline || sessionUnverified }

    public func setDeviceOnline(_ online: Bool) {
        guard online != deviceOnline else { return }
        let was = wanted
        deviceOnline = online
        changed(was)
    }

    public func setSessionUnverified(_ unverified: Bool) {
        guard unverified != sessionUnverified else { return }
        let was = wanted
        sessionUnverified = unverified
        changed(was)
    }

    private func changed(_ was: Bool) {
        switch (was, wanted) {
        case (false, true):
            pending?.cancel()
            pending = Task { [weak self, delay, pause] in
                await pause(delay)
                guard !Task.isCancelled, let self, self.wanted else { return }
                self.isShown = true
            }
        case (true, false):
            pending?.cancel()
            pending = nil
            isShown = false
            recoveries += 1
        default: break
        }
    }

    /// Lets a test wait for the delay that is running.
    func waitForPending() async { await pending?.value }
}
