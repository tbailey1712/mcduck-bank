#if DEBUG && os(macOS)
import AppKit

/// Screenshots only (Debug, emulator environment, Mac): `-snapshotTo <file>` writes a PNG of the app's own window
/// ten seconds after launch (`-snapshotDelay <s>` changes that), so a Mac capture needs no Screen Recording permission (the window server only hands our own windows to us). The app is sandboxed, so the file
/// must be inside its container (the script ios/scripts/screenshot-mac.sh passes such a path and copies it out).
enum DebugSnapshot {
    @MainActor static func scheduleIfAsked() {
        let args = ProcessInfo.processInfo.arguments
        guard AppEnvironment.current == .emulator, let i = args.firstIndex(of: "-snapshotTo"), i + 1 < args.count else { return }
        let path = args[i + 1]
        var delay = 10.0
        if let j = args.firstIndex(of: "-snapshotDelay"), j + 1 < args.count, let d = Double(args[j + 1]) { delay = d }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            func picture(_ window: NSWindow) -> Data? {
                // The window server's picture of our own window (needs no permission); it includes the sidebar's material.
                // Falls back to drawing the views, which cannot render that material.
                // A picture much smaller than the window means the window server caught it mid-animation: draw the views instead.
                if let cg = CGWindowListCreateImage(.null, .optionIncludingWindow, CGWindowID(window.windowNumber), [.boundsIgnoreFraming]),
                   CGFloat(cg.width) >= window.frame.width {
                    return NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])
                }
                guard let view = window.contentView?.superview ?? window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return nil }
                view.cacheDisplay(in: view.bounds, to: rep)
                return rep.representation(using: .png, properties: [:])
            }
            guard let window = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil && $0.sheetParent == nil }) else { return }
            try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            // A sheet is a window of its own: its picture goes beside the main one, as `<name>-sheet.png`.
            if let sheet = window.attachedSheet, let png = picture(sheet) {
                try? png.write(to: URL(fileURLWithPath: (path as NSString).deletingPathExtension + "-sheet.png"))
            }
            guard let png = picture(window) else { return }
            try? png.write(to: URL(fileURLWithPath: path))
        }
    }
}
#endif
