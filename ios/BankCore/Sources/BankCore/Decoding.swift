import Foundation

/// Lets the package read Firestore timestamps without importing Firebase; the app conforms `Timestamp`.
public protocol TimestampLike { var dateValue: Date { get } }
extension Date: TimestampLike { public var dateValue: Date { self } }

public struct DecodeError: Error, Equatable {
    public let path: String
    public let field: String
    public init(path: String = "", field: String) { self.path = path; self.field = field }
}

public enum Decode {
    /// Decodes each document on its own so one bad document cannot blank a whole list.
    public static func list<T>(_ docs: [(id: String, data: [String: Any])],
                               _ one: (String, [String: Any]) throws -> T) -> (items: [T], skipped: [DecodeError]) {
        var items: [T] = []
        var skipped: [DecodeError] = []
        for doc in docs {
            do { items.append(try one(doc.id, doc.data)) }
            catch let e as DecodeError { skipped.append(e) }
            catch { skipped.append(DecodeError(path: doc.id, field: "")) }
        }
        return (items, skipped)
    }

    public static func account(id: String, _ d: [String: Any]) throws -> Account {
        let r = Reader(path: "accounts/\(id)", d)
        let held = try r.cents("held_cents")
        guard held.value >= 0 else { throw DecodeError(path: r.path, field: "held_cents") }
        return Account(id: id, displayName: r.optString("displayName") ?? "", email: r.optString("email") ?? "",
                       balance: try r.cents("balance_cents"), held: held)
    }

    public static func ledgerRow(id: String, _ d: [String: Any]) throws -> LedgerRow {
        let r = Reader(path: "transactions/\(id)", d)
        let rawType = try r.string("transaction_type")
        guard let dir = Direction(rawValue: try r.string("direction")) else {
            throw DecodeError(path: r.path, field: "direction")
        }
        return LedgerRow(
            id: id, userId: try r.string("user_id"), amount: try r.positiveCents("amount_cents"), direction: dir,
            type: EntryType(rawValue: rawType), rawType: rawType,
            description: r.optString("description") ?? "", timestamp: try r.date("timestamp"),
            businessDate: r.optString("business_date") ?? "", transferId: try r.string("transfer_id"),
            balanceAfter: try r.optCents("balance_after_cents"), requestId: r.optString("request_id"),
            reverses: r.optString("reverses"), reversedBy: r.optString("reversed_by"))
    }

    public static func request(id: String, _ d: [String: Any]) throws -> WithdrawalRequest {
        let r = Reader(path: "withdrawal_tasks/\(id)", d)
        guard let status = RequestStatus(rawValue: try r.string("status")) else {
            throw DecodeError(path: r.path, field: "status")
        }
        return WithdrawalRequest(
            id: id, userId: try r.string("user_id"), amount: try r.positiveCents("amount_cents"),
            description: r.optString("description") ?? "", status: status, createdAt: try r.date("created_at"),
            reason: r.optString("reason"), transferId: r.optString("transfer_id"),
            reversedByTransferId: r.optString("reversed_by_transfer_id"))
    }

    public static func rateChange(id: String, _ d: [String: Any]) throws -> RateChange {
        let r = Reader(path: "rate_changes/\(id)", d)
        guard let status = RateChangeStatus(rawValue: try r.string("status")) else {
            throw DecodeError(path: r.path, field: "status")
        }
        return RateChange(
            id: id, status: status, currentPercent: try r.percent("current_rate_percent"),
            proposedPercent: try r.percent("proposed_rate_percent"),
            benchmarkPercent: try r.percent("benchmark_percent"),
            premiumPercent: try r.percent("premium_percent"), createdAt: try r.date("created_at"))
    }

    public static func bank(id: String, _ d: [String: Any]) throws -> Bank {
        let r = Reader(path: "banks/\(id)", d)
        return Bank(id: id, name: r.optString("name") ?? "", allowNewUsers: try r.bool("allow_new_users"),
                    ratePercent: try r.percent("interest_rate_annual_percent"),
                    premiumPercent: try r.percent("interest_premium_percent"),
                    benchmarkPercent: try r.percent("interest_benchmark_percent"))
    }

    public static func settings(_ d: [String: Any]) throws -> BankSettings {
        let r = Reader(path: "private/settings", d)
        return BankSettings(
            houseAccountUid: try r.string("house_account_uid"),
            managerUids: (d["manager_uids"] as? [Any])?.compactMap { $0 as? String } ?? [],
            pendingRateChangeId: r.optString("pending_rate_change_id"),
            latestBenchmarkPercent: try r.optPercent("latest_benchmark_percent"),
            latestBenchmarkDate: r.optString("latest_benchmark_date"))
    }

    /// Native entries have `created_at` and `action`; migrated ones have `timestamp` and `event_type`.
    public static func audit(id: String, _ d: [String: Any]) throws -> AuditEntry {
        let r = Reader(path: "audit_logs/\(id)", d)
        let at: Date
        if let t = r.optDate("created_at") { at = t }
        else if let t = r.optDate("timestamp") { at = t }
        else { throw DecodeError(path: r.path, field: "created_at") }
        let action = r.optString("action") ?? r.optString("event_type") ?? ""
        return AuditEntry(id: id, at: at, actorUid: r.optString("actor_uid") ?? r.optString("user_id"), action: action,
                          targetUid: r.optString("target_uid") ?? (d["target"] as? [String: Any])?["target_id"] as? String,
                          summary: action)
    }
}

/// Reads one Firestore document's fields. Absent and `NSNull` are both "missing".
struct Reader {
    let path: String
    let d: [String: Any]
    init(path: String, _ d: [String: Any]) { self.path = path; self.d = d }

    private func raw(_ f: String) -> Any? {
        guard let v = d[f], !(v is NSNull) else { return nil }
        return v
    }
    private func bad(_ f: String) -> DecodeError { DecodeError(path: path, field: f) }

    func string(_ f: String) throws -> String {
        guard let s = raw(f) as? String else { throw bad(f) }
        return s
    }
    func optString(_ f: String) -> String? { raw(f) as? String }

    func bool(_ f: String) throws -> Bool {
        guard let b = raw(f), Reader.isBool(b), let v = b as? Bool else { throw bad(f) }
        return v
    }

    func date(_ f: String) throws -> Date {
        guard let t = raw(f) as? TimestampLike else { throw bad(f) }
        return t.dateValue
    }
    func optDate(_ f: String) -> Date? { (raw(f) as? TimestampLike)?.dateValue }

    /// An amount that is always 1 cent or more.
    func positiveCents(_ f: String) throws -> Cents {
        let c = try cents(f)
        guard c.value >= 1 else { throw bad(f) }
        return c
    }

    func cents(_ f: String) throws -> Cents {
        guard let v = raw(f), let i = Reader.wholeNumber(v) else { throw bad(f) }
        return Cents(value: i)
    }
    func optCents(_ f: String) throws -> Cents? {
        raw(f) == nil ? nil : try cents(f)
    }

    func percent(_ f: String) throws -> Decimal {
        guard let v = raw(f), let n = Reader.number(v) else { throw bad(f) }
        if let d = n as? NSDecimalNumber { return d.decimalValue }
        if let i = Reader.wholeNumber(n) { return Decimal(i) }
        // Swift's shortest round-trip text, so 0.07 stays 0.07 (NSNumber.stringValue adds noise digits).
        let dbl = n.doubleValue
        guard dbl.isFinite, let dec = Decimal(string: "\(dbl)") else { throw bad(f) }
        return dec
    }
    func optPercent(_ f: String) throws -> Decimal? {
        raw(f) == nil ? nil : try percent(f)
    }

    // MARK: numbers

    static func isBool(_ v: Any) -> Bool {
        #if canImport(Darwin)
        return CFGetTypeID(v as AnyObject) == CFBooleanGetTypeID()
        #else
        return v is Bool && !(v is Int)
        #endif
    }

    /// The value as an NSNumber, if it is a number and not a Boolean, string or anything else.
    static func number(_ v: Any) -> NSNumber? {
        if isBool(v) || v is String { return nil }
        return v as? NSNumber
    }

    /// An integer, however the number happens to be typed; fractions are refused.
    static func wholeNumber(_ v: Any) -> Int? {
        guard let n = number(v) else { return nil }
        let dbl = n.doubleValue
        guard dbl.isFinite, dbl == dbl.rounded(), abs(dbl) < 9_007_199_254_740_992 else { return nil }
        return Int(exactly: n.int64Value)
    }
}
