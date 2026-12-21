import Foundation
import Observation

/// Which sheets that hold something the person typed or sent (Request withdrawal, Add transaction, Reverse, and the
/// reject-note sheet) are open right now. Each sheet reports itself
/// when it appears and when it goes. While any is open, nothing from outside may replace the screen under it: a
/// tapped notification waits (`PushCoordinator.routeToFollow`), and the Mac Sign Out menu item is not offered.
/// A sheet that holds an unknown outcome is open until the person closes it through its own close path.
@MainActor
@Observable
public final class SheetGate {
    public private(set) var openSheets: Set<UUID> = []

    public init() {}

    public var isSheetOpen: Bool { !openSheets.isEmpty }
    /// A route (notification tap) may be followed only when no sending sheet is open.
    public var mayFollowRoute: Bool { openSheets.isEmpty }
    /// The Sign Out menu item is offered only when no sending sheet is open.
    public var mayOfferSignOut: Bool { openSheets.isEmpty }

    public func opened(_ id: UUID) { openSheets.insert(id) }
    public func closed(_ id: UUID) { openSheets.remove(id) }
}

/// Which layout a device gets. Decided by the device alone, so it never changes while the app runs: an iPhone always
/// gets the tab bar (Plus and Pro Max in landscape too), an iPad and a Mac the sidebar. A changing width (Split View,
/// a Mac window) only reflows the one split view, so no open sheet is ever torn down by a layout change.
public enum DeviceKind: Sendable { case phone, pad, mac }

public enum LayoutRule {
    public static func usesSidebar(_ device: DeviceKind) -> Bool {
        switch device {
        case .phone: return false
        case .pad, .mac: return true
        }
    }
}
