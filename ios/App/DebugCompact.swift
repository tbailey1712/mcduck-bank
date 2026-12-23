#if DEBUG && canImport(UIKit)
import UIKit

/// Screenshots only (Debug, emulator environment, iOS 18 or later): forces the compact horizontal size class on the
/// app's windows, which is what an iPad in Slide Over or a narrow Split View reports, so the collapsed split view can be
/// captured without driving Split View. `-forceCompact` does it one second after launch and keeps it;
/// `-flipCompactAfter <seconds>` goes regular -> compact -> regular (compact for `-compactSeconds <n>`, default 6);
/// `-compactControlFile <path>` lets a UI test drive it: the app polls the file and follows its text ("compact" or "regular").
enum DebugCompact {
    @MainActor static func runIfAsked() async {
        let args = DebugLaunch.arguments
        func number(_ flag: String) -> Double? {
            guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
            return Double(args[i + 1])
        }
        if let i = args.firstIndex(of: "-compactControlFile"), i + 1 < args.count {
            let path = args[i + 1]
            var last = ""
            while !Task.isCancelled {
                let text = ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if text != last, text == "compact" || text == "regular" { last = text; set(compact: text == "compact") }
                try? await Task.sleep(nanoseconds: 300_000_000)
            }
        } else if args.contains("-forceCompact") {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            set(compact: true)
        } else if let after = number("-flipCompactAfter") {
            try? await Task.sleep(nanoseconds: UInt64(after * 1_000_000_000))
            set(compact: true)
            try? await Task.sleep(nanoseconds: UInt64((number("-compactSeconds") ?? 6) * 1_000_000_000))
            set(compact: false)
        }
    }

    @MainActor private static func set(compact: Bool) {
        guard #available(iOS 18.0, *) else { return }
        for scene in UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }) {
            for window in scene.windows {
                if compact { window.traitOverrides.horizontalSizeClass = .compact }
                else { window.traitOverrides.remove(UITraitHorizontalSizeClass.self) }
            }
        }
    }
}
#endif
