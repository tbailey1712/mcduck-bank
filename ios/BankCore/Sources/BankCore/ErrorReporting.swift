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

    private static let money = try! NSRegularExpression(pattern: #"-?\$-?\d(?:[\d,]*\d)?(?:\.\d+)?"#)
    private static let email = try! NSRegularExpression(pattern: #"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#)

    /// The last line of defence: money and emails anywhere become placeholders, and everything after the first
    /// ": " (where a server puts the person's own words) is replaced by a placeholder.
    public static func scrub(_ text: String) -> String {
        var s = text
        for (re, placeholder) in [(money, "[amount]"), (email, "[email]")] {
            s = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: placeholder)
        }
        if let r = s.range(of: ": ") { s = String(s[..<r.upperBound]) + "[removed]" }
        return s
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
        let t = dsn.trimmingCharacters(in: .whitespacesAndNewlines)
        return !t.isEmpty && !t.hasPrefix("$(")
    }
}

/// What a screen holds to report failures: reports each failure kind once per action (a retry loop or a redraw
/// does not report again) and never one that `ReportPolicy` rejects.
@MainActor
public final class FailureReporter {
    private let reporter: ErrorReporting
    private let screen: String
    private var seen: Set<String> = []

    public init(screen: String, reporter: ErrorReporting = NoOpReporter()) {
        self.screen = screen
        self.reporter = reporter
    }

    /// `error` is what was thrown (before it was turned into a `BankError`), so an SDK error keeps its domain and code.
    public func failed(_ error: Error, action: String) {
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
