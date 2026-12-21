import Foundation

/// The launch arguments the screenshot and test tooling understands (`-startTab`, `-openEntry`, `-standInRole`, ...).
/// They are honoured only in a Debug build running in the emulator environment: a Debug build launched with
/// `-environment stage` or `production`, and every Release build, sees none of them.
enum DebugLaunch {
    static var arguments: [String] {
        #if DEBUG
        return AppEnvironment.current == .emulator ? ProcessInfo.processInfo.arguments : []
        #else
        return []
        #endif
    }
}
