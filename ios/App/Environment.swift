import Foundation

enum AppEnvironment {
    case emulator, stage, production

    var displayName: String {
        switch self {
        case .emulator: "Emulator"
        case .stage: "Stage"
        case .production: "Production"
        }
    }

    /// Debug builds default to the emulator; `-environment emulator|stage|production`
    /// on the launch arguments overrides it. Stage and Release builds are fixed
    /// by their build configuration.
    static var current: AppEnvironment {
        #if DEBUG
        let args = ProcessInfo.processInfo.arguments
        if let i = args.firstIndex(of: "-environment"), i + 1 < args.count {
            switch args[i + 1] {
            case "stage": return .stage
            case "production": return .production
            default: return .emulator
            }
        }
        return .emulator
        #elseif STAGE
        return .stage
        #else
        return .production
        #endif
    }

    /// Bundled Firebase config file (without extension) for non-emulator builds.
    var plistName: String? {
        switch self {
        case .emulator: nil
        case .stage: "GoogleService-Info-Stage"
        case .production: "GoogleService-Info"
        }
    }
}
