import Foundation

/// Where the app sends errors it cannot show a person a reason for. Errors only: never an event for a normal
/// outcome, and never anything personal (names, emails, uids, amounts, descriptions, ids, tokens).
public protocol ErrorReporting: Sendable { func report(_ error: Error, context: ReportContext) }

/// What the report says about where it happened. Every field is a fixed string written in code, except
/// `serverCode`, which is the server's code word (`internal`) and nothing else.
public struct ReportContext: Sendable, Equatable {
    public let screen: String
    public let action: String?
    public let serverCode: String?
    public init(screen: String, action: String?, serverCode: String?) {
        self.screen = screen; self.action = action; self.serverCode = serverCode
    }
}

/// Used by default (previews, tests) and whenever there is no DSN: does nothing at all.
public struct NoOpReporter: ErrorReporting {
    public init() {}
    public func report(_ error: Error, context: ReportContext) {}
}

/// A document that did not decode, described by collection and field name only: never the value, the document
/// id or any of its contents.
public struct DecodeFailure: Error, Equatable, Sendable {
    public let collection: String
    public let field: String
    public init(collection: String, field: String) {
        self.collection = ReportPolicy.codeWord(collection) ?? "unknown"
        self.field = ReportPolicy.codeWord(field) ?? "unknown"
    }
    /// `path` is "collection/documentId"; only the part before the first slash is kept.
    public init(path: String, field: String) {
        // A path with no slash is a bare document id: it is never used as a collection name.
        let parts = path.split(separator: "/", maxSplits: 1, omittingEmptySubsequences: false)
        self.init(collection: parts.count == 2 ? String(parts[0]) : "", field: field)
    }
    public init(_ e: DecodeError) { self.init(path: e.path, field: e.field) }
}

/// What the reporter sends: a fixed-shape message and tags.
public struct ReportEvent: Equatable, Sendable {
    public let message: String
    public let tags: [String: String]
}

public enum ReportPolicy {
    /// Expected outcomes and what the person caused or can fix (offline, refusals, sign-in) are not reported.
    /// The retryable codes `aborted`, `unavailable` and `deadline-exceeded` are expected too. Any other
    /// retryable code (`internal`, `unknown`, a local one) is a fault and is reported.
    public static func shouldReport(_ error: BankError) -> Bool {
        switch error {
        case .refused, .registrationClosed, .managersOnly, .notSignedIn, .notInABank, .keyReused, .offline:
            return false
        case .retryable(let code, _):
            return !["aborted", "unavailable", "deadline-exceeded"].contains(code)
        }
    }

    /// Anything that is not a `BankError` (decode failures, SDK errors, unknown errors) is reported, except cancellation.
    public static func shouldReport(any error: Error) -> Bool {
        if let e = error as? BankError { return shouldReport(e) }
        if error is CancellationError { return false }
        let ns = error as NSError
        // Connectivity and transient service answers from the SDKs are expected, like `.offline` and `unavailable`.
        if ns.domain == NSURLErrorDomain { return false }
        if transientDomains.contains(ns.domain), transientCodes.contains(ns.code) { return false }
        return true
    }

    /// Firestore and Functions share the gRPC numbering: cancelled 1, deadline-exceeded 4, aborted 10, unavailable 14.
    private static let transientDomains: Set<String> = ["FIRFirestoreErrorDomain", "com.firebase.functions"]
    private static let transientCodes: Set<Int> = [1, 4, 10, 14]

    /// `$1,234.56`, `-$5.00`, `$-5.00`, `$ 5.00`, `$.50`, `$7`.
    private static let money = try! NSRegularExpression(pattern: #"-?\$\s?-?(?:\d(?:[\d,]*\d)?(?:\.\d+)?|\.\d+)"#)
    /// An absolute or home-relative path inside text (two or more components): `/Users/robin/x`, `~/x/y`. Not a URL, not `and/or`.
    private static let path = try! NSRegularExpression(pattern: #"(?<![\w.:/\-])~?/(?:[^/\s]+/)+[^/\s:]*"#)
    private static let fileURL = try! NSRegularExpression(pattern: #"file://[^\s]*"#)
    private static let email = try! NSRegularExpression(pattern: #"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#)

    /// The last line of defence: money, emails and file paths anywhere become placeholders, and everything after the first
    /// ": " (where a server puts the person's own words) is replaced by a placeholder.
    public static func scrub(_ text: String) -> String {
        var s = text
        for (re, placeholder) in [(fileURL, "[path]"), (money, "[amount]"), (email, "[email]"), (path, "[path]")] {
            s = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: placeholder)
        }
        if let r = s.range(of: ": ") { s = String(s[..<r.upperBound]) + "[removed]" }
        return s
    }

    /// The last component of a file path (`/Users/robin/Downloads/McDuck Bank.app/Contents/MacOS/McDuck Bank` becomes
    /// `McDuck Bank`). The whole string is one path, so spaces are kept. A string with no slash is returned as it is.
    public static func lastPathComponent(_ path: String) -> String {
        var p = Substring(path)
        while p.hasSuffix("/") { p = p.dropLast() }
        guard let slash = p.lastIndex(of: "/") else { return String(p) }
        return String(p[p.index(after: slash)...])
    }

    /// True for a string that is a file path as a whole: starts with `/` or `~/`.
    public static func looksLikePath(_ text: String) -> Bool {
        (text.hasPrefix("/") || text.hasPrefix("~/")) && text.dropFirst().contains("/")
    }

    /// A text field of an event: a whole path becomes its last component; anything else is scrubbed.
    /// Both steps always apply: a path is reduced and the result is scrubbed too (a text that begins with a path may
    /// carry money, an email or a person's words after it).
    public static func scrubField(_ text: String) -> String {
        var t = text
        if t.hasPrefix("file://") { t = String(t.dropFirst(7)); t = t.removingPercentEncoding ?? t }
        guard looksLikePath(t) else { return scrub(t) }
        return scrub(reducePath(t))
    }

    /// The last component, except that a bare home folder (`/Users/robin`, `~/robin`, `/home/robin`) or a path whose last
    /// component repeats the home folder's name becomes a placeholder, because that component is an account name.
    static func reducePath(_ path: String) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        let last = lastPathComponent(path)
        if path.hasPrefix("~/") && parts.count <= 2 { return "[path]" }
        if let first = parts.first, first == "Users" || first == "home" {
            if parts.count <= 2 || (parts.count > 2 && last == parts[1]) { return "[path]" }
        }
        return last
    }

    /// Keys that name a machine, a host or a per-device identifier: dropped wherever they appear in an event's contexts.
    static let hostKeys: Set<String> = ["host", "hostname", "host_name", "server_name", "device_name", "device_app_hash", "app_id"]

    /// An event's contexts (`device`, `os`, `app`, ...): host and device names and ids dropped, every path reduced to its
    /// last component, every text scrubbed, numbers and booleans kept, anything else dropped.
    public static func scrubContexts(_ contexts: [String: [String: Any]]) -> [String: [String: Any]] {
        var out: [String: [String: Any]] = [:]
        for (key, value) in contexts {
            var cleaned = scrubValues(value)
            if key == "device" { cleaned["name"] = nil }
            out[key] = cleaned
        }
        return out
    }

    /// Recursive helper of `scrubContexts`; also used for exception mechanism data.
    public static func scrubValues(_ dict: [String: Any]) -> [String: Any] {
        var out: [String: Any] = [:]
        for (k, v) in dict where !hostKeys.contains(k) {
            if let cleaned = scrubAny(v) { out[k] = cleaned }
        }
        return out
    }

    private static func scrubAny(_ v: Any) -> Any? {
        switch v {
        case let s as String: return scrubField(s)
        case let n as NSNumber: return n
        case let d as [String: Any]: return scrubValues(d)
        case let a as [Any]: return a.compactMap(scrubAny)
        default: return nil
        }
    }

    /// A short word of letters, digits, `_`, `-` and `.`: safe to send. nil for anything else.
    static func codeWord(_ text: String, max: Int = 60) -> String? {
        guard !text.isEmpty, text.count <= max else { return nil }
        return text.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "_-.".contains($0)) }) ? text : nil
    }

    /// The server's code word of a retryable error (`internal`); "other" when it is not a plain word; nil for other errors.
    public static func serverCode(for error: Error) -> String? {
        guard case .retryable(let code, _)? = error as? BankError else { return nil }
        return codeWord(code) ?? "other"
    }

    /// The message and tags for a report. Never uses an error's text: a `BankError`'s message and an SDK error's
    /// description can hold names, amounts and document paths.
    public static func event(for error: Error, context: ReportContext) -> ReportEvent {
        scrubbed(kind: kind(of: error), context: context)
    }

    static func kind(of error: Error) -> String {
        if let e = error as? BankError {
            switch e {
            case .notSignedIn: return "bank-error not-signed-in"
            case .notInABank: return "bank-error not-in-a-bank"
            case .managersOnly: return "bank-error managers-only"
            case .registrationClosed: return "bank-error registration-closed"
            case .refused: return "bank-error refused"
            case .retryable: return "bank-error retryable \(serverCode(for: e) ?? "other")"
            case .keyReused: return "bank-error key-reused"
            case .offline: return "bank-error offline"
            }
        }
        if let f = error as? RawFault { return "\(f.domain) \(f.code)" }
        if let f = error as? FixedFault { return "fault \(f.kind)" }
        if let d = error as? DecodeFailure { return "decode-failure \(d.collection).\(d.field)" }
        if let d = error as? DecodeError { let f = DecodeFailure(d); return "decode-failure \(f.collection).\(f.field)" }
        let ns = error as NSError
        return "\(codeWord(ns.domain, max: 120) ?? "unknown-domain") \(ns.code)"
    }

    private static func scrubbed(kind: String, context: ReportContext) -> ReportEvent {
        var tags = ["screen": codeWord(context.screen) ?? "unknown"]
        if let a = context.action { tags["action"] = codeWord(a) ?? "unknown" }
        if let c = context.serverCode { tags["server_code"] = codeWord(c) ?? "other" }
        let where_ = tags["screen"]! + (tags["action"].map { "/" + $0 } ?? "")
        return ReportEvent(message: scrub("\(where_) \(kind)"), tags: tags)
    }
}

/// Whether the SDK may start. Pure, so the decision is tested without the SDK: an empty (or whitespace, or an
/// unexpanded `$(...)`) DSN and the emulator environment both mean no.
public enum ReportingStart {
    public static func shouldStart(dsn: String?, isEmulator: Bool) -> Bool {
        guard !isEmulator, let dsn else { return false }
        return isWellFormed(dsn.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// `http(s)://<key>@<host>/<project>`: a value that is empty, an unexpanded `$(...)`, or damaged (for example `https:`
    /// after a forgotten `$()` escape in the xcconfig file) is not a DSN, and the SDK is not started with it.
    public static func isWellFormed(_ dsn: String) -> Bool {
        guard !dsn.isEmpty, !dsn.hasPrefix("$("), let url = URL(string: dsn),
              let scheme = url.scheme, scheme == "https" || scheme == "http",
              let user = url.user, !user.isEmpty,
              let host = url.host, !host.isEmpty else { return false }
        return url.pathComponents.contains { $0 != "/" && !$0.isEmpty }
    }
}

/// What a screen holds to report failures: reports each failure kind once per action (a retry loop or a redraw
/// does not report again) and never one that `ReportPolicy` rejects.
@MainActor
public final class FailureReporter {
    private let reporter: ErrorReporting
    private let screen: String
    private var seen: Set<String> = []
    private let ledger: ReportedLedger

    public init(screen: String, reporter: ErrorReporting = NoOpReporter(), ledger: ReportedLedger = .shared) {
        self.screen = screen
        self.reporter = reporter
        self.ledger = ledger
    }

    /// Once per action and failure kind for the life of the screen's model (a retry loop reports once). Models are made
    /// again at each sign-in, so a new person's session starts with a clean slate; `Session` and `PushCoordinator` live
    /// for the whole run, so a fault that recurs there is counted once per launch.
    /// `error` is what was thrown (before it was turned into a `BankError`), so an SDK error keeps its domain and code.
    public func failed(_ error: Error, action: String) {
        // An error an adapter threw was already judged and, if it was a fault, reported there with its domain and code.
        if let e = error as? BankError, ledger.consume(e) { return }
        guard ReportPolicy.shouldReport(any: error) else { return }
        guard seen.insert(action + "|" + ReportPolicy.kind(of: error)).inserted else { return }
        reporter.report(error, context: ReportContext(screen: screen, action: action, serverCode: ReportPolicy.serverCode(for: error)))
    }

    /// For a `.failed` value a listener delivered.
    public func failed<T>(_ value: Loadable<T>, action: String) {
        if case .failed(let e) = value { failed(e, action: action) }
    }

    /// Rows that could not be decoded: one report per collection and field. `count` is how many were skipped;
    /// with no detail the failure is reported under `fallbackCollection` and field "unknown".
    public func skipped(count: Int, details: [DecodeFailure], action: String, fallbackCollection: String) {
        guard count > 0 else { return }
        for d in details.isEmpty ? [DecodeFailure(collection: fallbackCollection, field: "unknown")] : details { failed(d, action: action) }
    }
}

/// A fault named only by a fixed word from code (for example `unrecognised-role`).
public struct FixedFault: Error, Equatable, Sendable {
    public let kind: String
    public init(_ kind: String) { self.kind = ReportPolicy.codeWord(kind) ?? "unknown" }
}

/// An SDK error reduced to its domain and numeric code: never its text, user info or underlying errors.
public struct RawFault: Error, Equatable, Sendable {
    public let domain: String
    public let code: Int
    public init(domain: String, code: Int) {
        self.domain = ReportPolicy.codeWord(domain, max: 120) ?? "unknown-domain"
        self.code = code
    }
}

/// Where a raw error came from. The same code means different things: `failed-precondition` from a callable is the
/// server's refusal; from a Firestore read it is a missing index.
public enum FaultSource: Sendable { case callable, read, auth }

public enum SDKErrorDomain {
    public static let firestore = "FIRFirestoreErrorDomain"
    public static let functions = "com.firebase.functions"
    public static let auth = "FIRAuthErrorDomain"
    public static let googleSignIn = "com.google.GIDSignIn"
    public static let url = "NSURLErrorDomain"
    public static let appAuth = "org.openid.appauth.general"
}

extension ReportPolicy {
    /// Decided on the raw (domain, code) where the adapter still has it. `hasServerMessage` is true when a callable's
    /// error carried the server's own sentence (not the SDK's default text).
    ///
    /// | source | not reported | reported |
    /// |---|---|---|
    /// | callable / read | cancelled 1, deadline-exceeded 4, aborted 10, unavailable 14 (expected); permission-denied 7, unauthenticated 16 (a person not allowed) | unknown 2, resource-exhausted 8, unimplemented 12, internal 13, data-loss 15 |
    /// | callable | invalid-argument 3, not-found 5, already-exists 6, failed-precondition 9, out-of-range 11 WITH a server message (business refusal) | the same codes WITHOUT one (the SDK's own text: a function not deployed, a reply of the wrong shape) |
    /// | read | none of 3, 5, 6, 9, 11 | all of them (a missing index is failed-precondition; a bad query is invalid-argument) |
    /// | auth | network error, user gone/disabled/token expired, web sheet closed, too many requests, account exists; Google Sign-In `canceled` and `hasNoAuthInKeychain` | every other Firebase Auth or Google Sign-In code |
    /// | any | NSURLError (connectivity) | any other domain |
    public static func shouldReport(domain: String, code: Int, source: FaultSource, hasServerMessage: Bool = false) -> Bool {
        switch domain {
        case SDKErrorDomain.url:
            return false
        case SDKErrorDomain.firestore, SDKErrorDomain.functions:
            if [1, 4, 10, 14].contains(code) { return false }
            if [7, 16].contains(code) { return false }
            if source == .callable, [3, 5, 6, 9, 11].contains(code) { return !hasServerMessage }
            return true
        case SDKErrorDomain.auth:
            return ![17020, 17061, 17005, 17011, 17021, 17017, 17058, 17012, 17010].contains(code)
        case SDKErrorDomain.googleSignIn:
            return ![-5, -4].contains(code)
        case SDKErrorDomain.appAuth:
            return ![-3, -4, -5].contains(code)   // user cancelled, program cancelled, network error
        default:
            return true
        }
    }
}

/// BankErrors an adapter has already judged (and reported, if they were faults): the model that receives one must not
/// report it again. Entries are used once and expire after two minutes.
public final class ReportedLedger: @unchecked Sendable {
    public static let shared = ReportedLedger()
    private let lock = NSLock()
    private var entries: [(error: BankError, at: Date)] = []
    private let now: @Sendable () -> Date
    public init(now: @escaping @Sendable () -> Date = { Date() }) { self.now = now }

    public func note(_ error: BankError) {
        lock.withLock {
            let t = now()
            entries.removeAll { t.timeIntervalSince($0.at) > 120 }
            entries.append((error, t))
            if entries.count > 64 { entries.removeFirst(entries.count - 64) }
        }
    }

    /// True (once) when `error` was noted by an adapter.
    public func consume(_ error: BankError) -> Bool {
        lock.withLock {
            let t = now()
            entries.removeAll { t.timeIntervalSince($0.at) > 120 }
            guard let i = entries.firstIndex(where: { $0.error == error }) else { return false }
            entries.remove(at: i)
            return true
        }
    }
}

/// What an adapter holds: decides on the raw error, reports at most once per process for each (screen, action, kind),
/// and tells the ledger what it threw.
public final class FaultReporter: @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var seen: Set<String> = []

    private let reporter: ErrorReporting
    private let screen: String
    private let ledger: ReportedLedger

    public init(screen: String, reporter: ErrorReporting = NoOpReporter(), ledger: ReportedLedger = .shared) {
        self.screen = screen; self.reporter = reporter; self.ledger = ledger
    }

    /// Reports a raw SDK error if the policy says it is a fault, and notes the `BankError` the adapter will throw for it.
    @discardableResult
    public func raw(domain: String, code: Int, source: FaultSource, hasServerMessage: Bool = false,
                    action: String, thrown: BankError) -> BankError {
        ledger.note(thrown)
        if ReportPolicy.shouldReport(domain: domain, code: code, source: source, hasServerMessage: hasServerMessage) {
            send(RawFault(domain: domain, code: code), action: action)
        }
        return thrown
    }

    /// A document that did not decode (collection and field only).
    public func decode(_ e: DecodeError, action: String) { send(DecodeFailure(e), action: action) }

    /// A fault with a fixed name.
    public func fixed(_ kind: String, action: String) { send(FixedFault(kind), action: action) }

    private func send(_ error: Error, action: String) {
        let key = screen + "|" + action + "|" + ReportPolicy.kind(of: error)
        guard Self.lock.withLock({ Self.seen.insert(key).inserted }) else { return }
        reporter.report(error, context: ReportContext(screen: screen, action: action, serverCode: nil))
    }
}
