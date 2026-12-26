import Foundation

public enum Role: String, Sendable { case member, manager }
public enum EntryType: String, Sendable {
    case deposit, interest, withdrawal
    case serviceCharge = "service_charge"
    case bankfee, reversal
}
public enum RequestStatus: String, Sendable { case pending, approved, rejected, cancelled }
public enum RateChangeStatus: String, Sendable { case pending, approved, rejected, superseded }

public struct Account: Equatable, Sendable {
    public let id: String
    public let displayName: String
    public let email: String
    public let balance: Cents
    public let held: Cents
    /// The Google profile picture (https only); nil when missing or unusable.
    public let photoURL: URL?
    /// When the person last signed in, as the server recorded it; nil when it never has (older accounts and older servers).
    public let lastLoginAt: Date?
    /// Whether the account is paid interest on the 1st. Only a stored boolean `true` counts.
    public let interestBearing: Bool
    public var available: Cents { Cents(value: balance.value - held.value) }
    public init(id: String, displayName: String, email: String, balance: Cents, held: Cents, photoURL: URL? = nil,
                lastLoginAt: Date? = nil, interestBearing: Bool = false) {
        self.id = id; self.displayName = displayName; self.email = email
        self.balance = balance; self.held = held; self.photoURL = photoURL; self.lastLoginAt = lastLoginAt
        self.interestBearing = interestBearing
    }
}

public struct LedgerRow: Equatable, Sendable {
    public let id: String
    public let userId: String
    public let amount: Cents
    public let direction: Direction
    public let type: EntryType?
    public let rawType: String
    public let description: String
    public let timestamp: Date
    public let businessDate: String
    public let transferId: String
    public let balanceAfter: Cents?
    public let requestId: String?
    public let reverses: String?
    public let reversedBy: String?
    /// The old bank's original comment, word for word; only on migrated rows where it differed from `description`.
    public let legacyComment: String?
    public init(id: String, userId: String, amount: Cents, direction: Direction, type: EntryType?,
                rawType: String, description: String, timestamp: Date, businessDate: String,
                transferId: String, balanceAfter: Cents?, requestId: String?, reverses: String?,
                reversedBy: String?, legacyComment: String? = nil) {
        self.id = id; self.userId = userId; self.amount = amount; self.direction = direction
        self.type = type; self.rawType = rawType; self.description = description
        self.timestamp = timestamp; self.businessDate = businessDate; self.transferId = transferId
        self.balanceAfter = balanceAfter; self.requestId = requestId; self.reverses = reverses
        self.reversedBy = reversedBy; self.legacyComment = legacyComment
    }
}

public struct WithdrawalRequest: Equatable, Sendable {
    public let id: String
    public let userId: String
    public let amount: Cents
    public let description: String
    public let status: RequestStatus
    public let createdAt: Date
    public let reason: String?
    public let transferId: String?
    public let reversedByTransferId: String?
    /// When a manager decided it; nil while waiting and for a request its owner cancelled.
    public let decidedAt: Date?
    /// The last change to the document. Older documents may lack it: the waiting list then reads `createdAt`; only the
    /// completed list needs the real value (see `Decode.decidedRequest`).
    public let updatedAt: Date
    public let decidedBy: String?
    public init(id: String, userId: String, amount: Cents, description: String, status: RequestStatus,
                createdAt: Date, reason: String?, transferId: String?, reversedByTransferId: String?,
                decidedAt: Date? = nil, updatedAt: Date? = nil, decidedBy: String? = nil) {
        self.id = id; self.userId = userId; self.amount = amount; self.description = description
        self.status = status; self.createdAt = createdAt; self.reason = reason
        self.transferId = transferId; self.reversedByTransferId = reversedByTransferId
        self.decidedAt = decidedAt; self.updatedAt = updatedAt ?? createdAt; self.decidedBy = decidedBy
    }
}

public struct RateChange: Equatable, Sendable {
    public let id: String
    public let status: RateChangeStatus
    public let currentPercent: Decimal
    public let proposedPercent: Decimal
    public let benchmarkPercent: Decimal
    public let premiumPercent: Decimal
    public let createdAt: Date
    public init(id: String, status: RateChangeStatus, currentPercent: Decimal, proposedPercent: Decimal,
                benchmarkPercent: Decimal, premiumPercent: Decimal, createdAt: Date) {
        self.id = id; self.status = status; self.currentPercent = currentPercent
        self.proposedPercent = proposedPercent; self.benchmarkPercent = benchmarkPercent
        self.premiumPercent = premiumPercent; self.createdAt = createdAt
    }
}

public struct Bank: Equatable, Sendable {
    public let id: String
    public let name: String
    public let allowNewUsers: Bool
    public let ratePercent: Decimal
    public let premiumPercent: Decimal
    public let benchmarkPercent: Decimal
    public init(id: String, name: String, allowNewUsers: Bool, ratePercent: Decimal,
                premiumPercent: Decimal, benchmarkPercent: Decimal) {
        self.id = id; self.name = name; self.allowNewUsers = allowNewUsers
        self.ratePercent = ratePercent; self.premiumPercent = premiumPercent
        self.benchmarkPercent = benchmarkPercent
    }
}

public struct BankSettings: Equatable, Sendable {
    public let houseAccountUid: String
    public let managerUids: [String]
    public let pendingRateChangeId: String?
    public let latestBenchmarkPercent: Decimal?
    public let latestBenchmarkDate: String?
    public init(houseAccountUid: String, managerUids: [String], pendingRateChangeId: String?,
                latestBenchmarkPercent: Decimal?, latestBenchmarkDate: String?) {
        self.houseAccountUid = houseAccountUid; self.managerUids = managerUids
        self.pendingRateChangeId = pendingRateChangeId
        self.latestBenchmarkPercent = latestBenchmarkPercent
        self.latestBenchmarkDate = latestBenchmarkDate
    }
}

/// What an audit entry says about the change, from the fields the entry really has (never guessed). Ids, tokens,
/// idempotency keys and request ids are not carried at all.
public struct AuditDetails: Equatable, Sendable {
    /// The amount the entry is about (for a transfer: the leg on the target's account).
    public var amount: Cents?
    /// The raw type of the entry a transfer posted ("deposit", "service_charge", ...), or of an old transaction.
    public var entryType: String?
    /// A description a person typed (a manual entry's, a request's).
    public var text: String?
    /// A reason a person typed (a rejection's; a reversal's, which the server stores as the reversal's description).
    public var reason: String?
    /// A rate in percent: the proposed rate, or the rate approved.
    public var rate: Decimal?
    /// The rate it replaces.
    public var previousRate: Decimal?
    /// `bank.settings`: whether registration was opened.
    public var allowNewUsers: Bool?
    /// `account.interest_bearing`: whether interest was turned on.
    public var interestBearing: Bool?
    public var year: Int?
    public var month: Int?
    /// An old `cloud_function_executed` entry: the function that ran.
    public var functionName: String?
    /// `rate_change.supersede`: true when another proposal took its place, false when it was withdrawn (the server
    /// records `superseded_by: null` then); nil when the entry does not say.
    public var hasSuccessor: Bool?
    /// `auth.sign_in_refused`: the address that was refused, when the entry has one.
    public var email: String?
    public init(amount: Cents? = nil, entryType: String? = nil, text: String? = nil, reason: String? = nil,
                rate: Decimal? = nil, previousRate: Decimal? = nil, allowNewUsers: Bool? = nil,
                year: Int? = nil, month: Int? = nil, functionName: String? = nil, hasSuccessor: Bool? = nil, email: String? = nil,
                interestBearing: Bool? = nil) {
        self.amount = amount; self.entryType = entryType; self.text = text; self.reason = reason
        self.rate = rate; self.previousRate = previousRate; self.allowNewUsers = allowNewUsers
        self.year = year; self.month = month; self.functionName = functionName; self.hasSuccessor = hasSuccessor
        self.email = email; self.interestBearing = interestBearing
    }
}

public struct AuditEntry: Equatable, Sendable {
    public let id: String
    public let at: Date
    public let actorUid: String?
    public let action: String
    public let targetUid: String?
    /// Raw fallback (the action or event type); the readable sentence is built by `ActivityText`.
    public let summary: String
    public let details: AuditDetails
    public init(id: String, at: Date, actorUid: String?, action: String, targetUid: String?, summary: String,
                details: AuditDetails = AuditDetails()) {
        self.id = id; self.at = at; self.actorUid = actorUid; self.action = action
        self.targetUid = targetUid; self.summary = summary; self.details = details
    }
}

public struct StatementFailure: Equatable, Sendable {
    public let uid: String
    public let code: String
    public init(uid: String, code: String) { self.uid = uid; self.code = code }
}

public struct StatementsResult: Equatable, Sendable {
    public let year: Int
    public let month: Int
    public let sent: Int
    public let skipped: Int
    public let sentUids: [String]
    public let skippedUids: [String]
    public let failed: [StatementFailure]
    public let alreadyRequested: Bool
    public init(year: Int, month: Int, sent: Int, skipped: Int, sentUids: [String] = [],
                skippedUids: [String] = [], failed: [StatementFailure] = [], alreadyRequested: Bool = false) {
        self.year = year; self.month = month; self.sent = sent; self.skipped = skipped
        self.sentUids = sentUids; self.skippedUids = skippedUids; self.failed = failed
        self.alreadyRequested = alreadyRequested
    }
}
