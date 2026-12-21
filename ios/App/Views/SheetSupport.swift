import SwiftUI
import BankCore

/// A sending sheet tells the `SheetGate` it is open for as long as it is on screen, so that nothing from outside (a
/// notification tap, the Mac Sign Out item) replaces the screen under it. The gate is closed again by the sheet going
/// away, which for a sheet holding an unknown outcome only happens through its own close path.
private struct RegistersAsSendingSheet: ViewModifier {
    @Environment(SheetGate.self) private var gate: SheetGate?
    @State private var id = UUID()

    func body(content: Content) -> some View {
        content
            .onAppear { gate?.opened(id) }
            .onDisappear { gate?.closed(id) }
    }
}

extension View {
    func registersAsSendingSheet() -> some View { modifier(RegistersAsSendingSheet()) }

    /// A Mac sheet has no detents; this gives it a fixed width and a sensible height. No effect on iOS.
    @ViewBuilder func macSheetSize(width: CGFloat = 460, height: CGFloat) -> some View {
        #if os(macOS)
        frame(width: width, height: height)
        #else
        self
        #endif
    }
}
