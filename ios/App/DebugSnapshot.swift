#if DEBUG && os(macOS)
import AppKit

/// Screenshots only (Debug, emulator environment, Mac): `-snapshotTo <file>` writes a PNG of the app's own window
/// ten seconds after launch, so a Mac capture needs no Screen Recording permission (the window server only hands our own windows to us). The app is sandboxed, so the file
/// must be inside its container (the script ios/scripts/screenshot-mac.sh passes such a path and copies it out).
enum DebugSnapshot {
    @MainActor static func scheduleIfAsked() {
        let args = ProcessInfo.processInfo.arguments
        guard AppEnvironment.current == .emulator, let i = args.firstIndex(of: "-snapshotTo"), i + 1 < args.count else { return }
        let path = args[i + 1]
        DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
            guard let window = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }) else { return }
            // The window server's picture of our own window (needs no permission); it includes the sidebar's material.
            // Falls back to drawing the views, which cannot render that material.
            let png: Data?
            if let cg = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(window.windowNumber), [.boundsIgnoreFraming]) {
                png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
            } else if let view = window.contentView?.superview ?? window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                view.cacheDisplay(in: view.bounds, to: rep)
                png = rep.representation(using: .png, properties: [:])
            } else { png = nil }
            guard let png else { return }
            try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try? png.write(to: URL(fileURLWithPath: path))
        }
    }
}
#endif
