import Foundation
import FirebaseCore
import FirebaseFunctions
import FirebaseAuth
import BankCore

/// The fourteen callables of the server contract (section 2), sent exactly as specified: camelCase fields,
/// optional fields omitted rather than null, `amountCents` an integer, `premiumPercent` a decimal number.
/// Throws only `BankError`.
final class FirebaseBankCalls: BankCalling, @unchecked Sendable {
    static let region = "us-central1"
    /// URL errors that mean "no connection".
    static let offlineURLErrors: Set<Int> = [
        NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost, NSURLErrorDataNotAllowed,
        NSURLErrorInternationalRoamingOff, NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost,
        NSURLErrorDNSLookupFailed,
    ]

    private let faults: FaultReporter

    init(reporter: ErrorReporting = NoOpReporter()) { faults = FaultReporter(screen: "calls", reporter: reporter) }

    private var functions: Functions { Functions.functions(region: Self.region) }

    /// The BankError for what a callable threw. A raw SDK error is reported here, where its domain and code are still
    /// known (see `ReportPolicy.shouldReport(domain:code:source:hasServerMessage:)`), and the BankError is noted so the
    /// model that receives it does not report it again. `action` is the callable's name, a fixed string.
    func failed(_ error: Error, action: String) -> BankError {
        let mapped = Self.map(error)
        if error is BankError { return mapped }
        let ns = error as NSError
        var hasServerMessage = false
        if ns.domain == FunctionsErrorDomain, let code = FunctionsErrorCode(rawValue: ns.code) {
            hasServerMessage = !Self.isSDKText(ns.localizedDescription, code: Self.codeString(code))
        }
        return faults.raw(domain: ns.domain, code: ns.code, source: .callable, hasServerMessage: hasServerMessage,
                          action: action, thrown: mapped)
    }

    /// Sends one callable and returns the response object. Everything thrown is a BankError.
    func send(_ name: String, _ data: [String: Any]?, timeout: TimeInterval = 60) async throws -> [String: Any] {
        let callable = functions.httpsCallable(name)
        callable.timeoutInterval = timeout
        do {
            let result = try await callable.call(data)
            return result.data as? [String: Any] ?? [:]
        } catch {
            throw failed(error, action: name)
        }
    }

    /// Auth could not reach its servers (for example to refresh an expired ID token). The Functions SDK fetches the token before
    /// it sends the call and throws that error as it is, so a callable can fail this way. Shared with `FirebaseAuthClient.map`.
    static func isAuthNetworkError(_ ns: NSError) -> Bool {
        ns.domain == AuthErrorDomain && ns.code == AuthErrorCode.networkError.rawValue
    }

    static func map(_ error: Error) -> BankError {
        if let e = error as? BankError { return e }
        let ns = error as NSError
        if isAuthNetworkError(ns) { return .offline }
        if ns.domain == FunctionsErrorDomain, let code = FunctionsErrorCode(rawValue: ns.code) {
            if code == .unavailable || code == .deadlineExceeded, let under = ns.userInfo[NSUnderlyingErrorKey] as? NSError,
               under.domain == NSURLErrorDomain, offlineURLErrors.contains(under.code) {
                return .offline
            }
            return bankError(code: codeString(code), sdkMessage: ns.localizedDescription)
        }
        if ns.domain == NSURLErrorDomain, offlineURLErrors.contains(ns.code) { return .offline }
        return .retryable(code: "unknown", message: "Something went wrong. Please try again.")
    }

    /// The sentence the person may read for a code when the SDK, not the server, made the error text.
    static func fallbackMessage(for code: String) -> String {
        switch code {
        case "deadline-exceeded": return "The request took too long. Send the same request again."
        case "unavailable": return "The service is unavailable. Send the same request again."
        case "aborted": return "The bank was busy. Send the same request again."
        case "unauthenticated": return "Sign in first."
        default: return "The server could not complete this request."
        }
    }

    /// True when `message` is text the SDK makes itself: empty, the upper-case code name ("DEADLINE EXCEEDED"),
    /// or a complaint about the reply's shape ("Response was not a dictionary."). Server sentences are never these.
    static func isSDKText(_ message: String, code: String) -> Bool {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.hasPrefix("Response ") { return true }
        return trimmed == code.replacingOccurrences(of: "-", with: " ").uppercased()
    }

    /// Pure: the BankError for a callable error code (hyphenated) and the text the SDK carried.
    static func bankError(code: String, sdkMessage: String) -> BankError {
        if sdkMessage.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("Response ") {
            return .retryable(code: "internal", message: fallbackMessage(for: "internal"))
        }
        let message = isSDKText(sdkMessage, code: code) ? fallbackMessage(for: code) : sdkMessage
        return BankError.from(code: code, message: message)
    }

    /// The hyphenated Firebase code string for a `FunctionsErrorCode`.
    static func codeString(_ code: FunctionsErrorCode) -> String {
        switch code {
        case .OK: return "ok"
        case .cancelled: return "cancelled"
        case .unknown: return "unknown"
        case .invalidArgument: return "invalid-argument"
        case .deadlineExceeded: return "deadline-exceeded"
        case .notFound: return "not-found"
        case .alreadyExists: return "already-exists"
        case .permissionDenied: return "permission-denied"
        case .resourceExhausted: return "resource-exhausted"
        case .failedPrecondition: return "failed-precondition"
        case .aborted: return "aborted"
        case .outOfRange: return "out-of-range"
        case .unimplemented: return "unimplemented"
        case .internal: return "internal"
        case .unavailable: return "unavailable"
        case .dataLoss: return "data-loss"
        case .unauthenticated: return "unauthenticated"
        @unknown default: return "unknown"
        }
    }

    private static let badReply = BankError.retryable(code: "internal", message: "The server could not complete this request.")

    private func string(_ r: [String: Any], _ field: String) throws -> String {
        guard let v = r[field] as? String else { throw Self.badReply }
        return v
    }

    // MARK: BankCalling

    func createAccount(signIn: Bool) async throws -> (bankId: String, created: Bool) {
        // Only a fresh Google sign-in says so; every other call sends no data, exactly as before.
        try Self.accountReply(try await send("createAccount", signIn ? ["signIn": true] : nil))
    }

    private static func accountReply(_ r: [String: Any]) throws -> (bankId: String, created: Bool) {
        guard let bankId = r["bankId"] as? String, let created = r["created"] as? Bool else { throw badReply }
        return (bankId, created)
    }

    /// The launch check-in: the same call and data as `createAccount(signIn: false)`, with the short launch limit. A timeout
    /// reaches the app as `deadline-exceeded`, which `Session` treats like no connection for this one call only.
    func launchCheckIn() async throws -> (bankId: String, created: Bool) {
        try Self.accountReply(try await send("createAccount", nil, timeout: Session.launchCheckInTimeout))
    }

    func createWithdrawalRequest(key: OperationKey, amount: Cents, description: String) async throws -> String {
        let r = try await send("createWithdrawalRequest",
                               ["key": key.value, "amountCents": NSNumber(value: amount.value), "description": description])
        return try string(r, "requestId")
    }

    func cancelWithdrawalRequest(key: OperationKey, requestId: String) async throws {
        _ = try await send("cancelWithdrawalRequest", ["key": key.value, "requestId": requestId])
    }

    func approveWithdrawalRequest(key: OperationKey, requestId: String) async throws -> String {
        let r = try await send("approveWithdrawalRequest", ["key": key.value, "requestId": requestId])
        return try string(r, "transferId")
    }

    func rejectWithdrawalRequest(key: OperationKey, requestId: String, reason: String?) async throws {
        var data: [String: Any] = ["key": key.value, "requestId": requestId]
        if let reason { data["reason"] = reason }
        _ = try await send("rejectWithdrawalRequest", data)
    }

    /// The exact data of `reopenWithdrawalRequest` and `cancelDecidedWithdrawalRequest`.
    static func decidedRequestPayload(key: OperationKey, requestId: String, reason: String) -> [String: Any] {
        ["key": key.value, "requestId": requestId, "reason": reason]
    }

    func reopenWithdrawalRequest(key: OperationKey, requestId: String, reason: String) async throws {
        _ = try await send("reopenWithdrawalRequest", Self.decidedRequestPayload(key: key, requestId: requestId, reason: reason))
    }

    func cancelDecidedWithdrawalRequest(key: OperationKey, requestId: String, reason: String) async throws {
        _ = try await send("cancelDecidedWithdrawalRequest", Self.decidedRequestPayload(key: key, requestId: requestId, reason: reason))
    }

    func adminCreateTransaction(key: OperationKey, uid: String, type: EntryType, amount: Cents,
                                description: String?, businessDate: String?) async throws -> Cents {
        var data: [String: Any] = ["key": key.value, "uid": uid, "type": type.rawValue, "amountCents": NSNumber(value: amount.value)]
        if let description { data["description"] = description }
        if let businessDate { data["businessDate"] = businessDate }
        let r = try await send("adminCreateTransaction", data)
        guard let after = (r["balanceAfterCents"] as? NSNumber)?.intValue else { throw Self.badReply }
        return Cents(value: after)
    }

    func reverseTransaction(key: OperationKey, transferId: String, reason: String) async throws -> [String] {
        let r = try await send("reverseTransaction", ["key": key.value, "transferId": transferId, "reason": reason])
        guard let negative = r["negativeUids"] as? [String] else { throw Self.badReply }   // never hide a below-zero report
        return negative
    }

    func approveRateChange(key: OperationKey, rateChangeId: String) async throws {
        _ = try await send("approveRateChange", ["key": key.value, "rateChangeId": rateChangeId])
    }

    func rejectRateChange(key: OperationKey, rateChangeId: String) async throws {
        _ = try await send("rejectRateChange", ["key": key.value, "rateChangeId": rateChangeId])
    }

    func setInterestBearing(key: OperationKey, uid: String, interestBearing: Bool) async throws {
        _ = try await send("setInterestBearing", ["key": key.value, "uid": uid, "interestBearing": interestBearing])
    }

    func updateBankSettings(key: OperationKey, premiumPercent: Decimal?, allowNewUsers: Bool?) async throws -> String? {
        var data: [String: Any] = ["key": key.value]
        if let premiumPercent { data["premiumPercent"] = NSDecimalNumber(decimal: premiumPercent) }
        if let allowNewUsers { data["allowNewUsers"] = allowNewUsers }
        let r = try await send("updateBankSettings", data)
        return r["rateChangeId"] as? String
    }

    func sendStatements(key: OperationKey, uid: String?, year: Int?, month: Int?) async throws -> StatementsResult {
        var data: [String: Any] = ["key": key.value]
        if let uid { data["uid"] = uid }
        if let year { data["year"] = NSNumber(value: year) }
        if let month { data["month"] = NSNumber(value: month) }
        let r = try await send("sendStatements", data, timeout: 300)
        guard let y = (r["year"] as? NSNumber)?.intValue, let m = (r["month"] as? NSNumber)?.intValue else { throw Self.badReply }
        func int(_ f: String) -> Int { (r[f] as? NSNumber)?.intValue ?? 0 }
        let failed = (r["failed"] as? [[String: Any]] ?? []).compactMap { f -> StatementFailure? in
            guard let uid = f["uid"] as? String else { return nil }
            return StatementFailure(uid: uid, code: f["code"] as? String ?? "unknown")
        }
        return StatementsResult(year: y, month: m, sent: int("sent"), skipped: int("skipped"),
                                sentUids: r["sentUids"] as? [String] ?? [], skippedUids: r["skippedUids"] as? [String] ?? [],
                                failed: failed, alreadyRequested: r["alreadyRequested"] as? Bool ?? false)
    }

    func setupAdmin(key: OperationKey, uid: String) async throws {
        _ = try await send("setupAdmin", ["key": key.value, "uid": uid])
    }
}
