import Foundation
import Observation

/// The Reverse sheet (contract 2.9): undoes one entry, with a mandatory reason. It reverses money, so it follows the
/// send-sheet rules of `RequestWithdrawalModel`:
/// - the call carries the entry's TRANSFER id, never its row id, and reverses every row of the transfer together;
/// - one `BankOperation` (one key) exists for one reason; a retry after an unknown outcome (timeout, offline,
///   unavailable) reuses it, so the server answers a replay and never reverses twice;
/// - any edit of the reason drops the operation, so changed input goes out under a new key; an unknown outcome that an
///   edit abandons is remembered, and the sheet keeps saying an earlier attempt may have gone through;
/// - nothing is resent automatically, and a second `send()` while one is in flight is ignored, as is any after `.sent`.
@MainActor
@Observable
public final class ReverseModel {
    public enum State: Equatable { case editing, sending, sent, failed(BankError) }

    /// The server counts JavaScript string length (UTF-16 code units) of the trimmed reason.
    public static let maxReasonUnits = 500
    public static let dismissWarningText =
        "This reversal may or may not have gone through. If it did, the entry shows as reversed in the history. Check the history before trying again."
    public static let earlierAttemptText =
        "An earlier attempt may also have gone through. If this is refused as already reversed, the entry was reversed."

    /// False for a reversal (it cannot be reversed) and for an entry that is already reversed.
    public static func isReversible(_ row: LedgerRow) -> Bool { unavailableReason(for: row) == nil }

    private static func unavailableReason(for row: LedgerRow) -> String? {
        if row.type == .reversal || row.rawType == EntryType.reversal.rawValue || row.reverses != nil {
            return "A reversal cannot be reversed."
        }
        if row.reversedBy != nil { return "This entry has already been reversed." }
        return nil
    }

    public let row: LedgerRow
    public private(set) var state: State = .editing
    /// True while the CURRENT operation ended with an unknown outcome.
    public private(set) var mayHaveBeenSent = false
    /// An earlier attempt with an unknown outcome was left behind by an edit (a new key was used since).
    public private(set) var earlierAttemptMayExist = false
    /// The accounts the server reports below zero after the reversal.
    public private(set) var negativeUids: [String] = []
    /// The reason as it was sent; nil until the entry was reversed.
    private var sentReason: String?

    private var text = ""
    public var reason: String {
        get { text }
        set {
            guard fieldsEnabled, newValue != text else { return }
            text = newValue
            if mayHaveBeenSent { earlierAttemptMayExist = true; mayHaveBeenSent = false }
            operation = nil
            if case .failed = state { state = .editing }
        }
    }

    @ObservationIgnored private let calls: BankCalling
    @ObservationIgnored private let failures: FailureReporter
    @ObservationIgnored private let accounts: [Account]
    @ObservationIgnored private let houseUid: String?
    @ObservationIgnored private let retryDelays: [TimeInterval]
    @ObservationIgnored private var operation: BankOperation<[String]>?

    /// `accounts` give the owner's name and the names of accounts left below zero; `houseUid` tells a withdrawal paid into
    /// the house account from the house account's own entries. `retryDelays` stay empty in the app (nothing is resent
    /// by itself); they exist only for tests.
    public init(row: LedgerRow, calls: BankCalling, accounts: [Account] = [], houseUid: String? = nil,
                retryDelays: [TimeInterval] = [], reporter: ErrorReporting = NoOpReporter()) {
        self.failures = FailureReporter(screen: "reverse", reporter: reporter)
        self.row = row
        self.calls = calls
        self.accounts = accounts
        self.houseUid = houseUid
        self.retryDelays = retryDelays
    }

    // MARK: what the sheet says

    private func name(of uid: String) -> String? {
        guard let a = accounts.first(where: { $0.id == uid }) else { return nil }
        let n = a.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return n.isEmpty ? a.email : n
    }

    /// "This account" when the owner is not known.
    public var accountName: String { name(of: row.userId) ?? "This account" }
    public var dateText: String { DisplayText.longDate(businessDate: row.businessDate) ?? row.businessDate }
    /// "Withdrawal (-$15.00)"
    public var summaryTitle: String { "\(row.displayTitle) (\(Money.formatSigned(row.amount, direction: row.direction)))" }
    public var summaryLines: [String] {
        ["Account: \(accountName)" + (row.userId == houseUid ? " (house account)" : ""), "Dated: \(dateText)"]
    }

    private enum Scope { case single, memberSideOfTwoLegs, houseSideOfTwoLegs, maybeTwoLegs }

    /// Which accounts the reversal touches, from the row alone (the other row is not loaded). A withdrawal is posted as
    /// `{key}_0` on the member and `{key}_1`, a deposit, on the house account (contract 2.8; approvals and migrated
    /// withdrawals the same way, with the request id or the withdrawal's `migrated_` transfer id on the house row).
    private var scope: Scope {
        let isHouseRow = row.userId == houseUid
        let houseLeg = row.type == .deposit && (row.id == row.transferId + "_1" || row.requestId != nil
            || (row.transferId.hasPrefix("migrated_") && row.transferId != "migrated_" + row.id))
        if houseLeg && (isHouseRow || houseUid == nil) { return .houseSideOfTwoLegs }
        if row.type == .withdrawal && !isHouseRow {
            return houseUid == nil || row.transferId.hasPrefix("migrated_") ? .maybeTwoLegs : .memberSideOfTwoLegs
        }
        return .single
    }

    private var houseLabel: String {
        houseUid.flatMap(name(of:)).map { "the house account (\($0))" } ?? "the house account"
    }

    /// What else changes, said only when it is true: another account is also reversed and, on the house side, its owner is told.
    public var scopeNotes: [String] {
        switch scope {
        case .single: return []
        case .memberSideOfTwoLegs: return ["This also reverses the matching deposit in \(houseLabel)."]
        case .maybeTwoLegs: return ["If a house-account deposit was posted together with this withdrawal, it is reversed too."]
        case .houseSideOfTwoLegs:
            return ["This is the house side of a customer's withdrawal. Reversing it also returns the money to that customer's account, and they will be notified."]
        }
    }

    public var ownerNotice: String {
        if scope == .houseSideOfTwoLegs {      // the server tells the customer and not the house (contract 2.9)
            return "The customer who made the withdrawal will be notified and will see this reason in their transaction history."
        }
        let who = name(of: row.userId) ?? "The account owner"
        return "\(who) will be notified and will see this reason in their transaction history."
    }

    public var successSentence: String {
        let base = "Reversed the \(row.displayTitle.lowercased()) of \(Money.format(row.amount)) on \(accountName == "This account" ? "this account" : accountName + "'s account")."
        return base + (matchingEntrySentence.map { " " + $0 } ?? "")
    }

    private var matchingEntrySentence: String? {
        switch scope {
        case .memberSideOfTwoLegs: return "It also reversed the matching deposit in the house account."
        case .houseSideOfTwoLegs: return "It also reversed the matching withdrawal on a customer's account."
        case .single, .maybeTwoLegs: return nil
        }
    }

    /// "Robin's balance is now below zero." for each account the server reports, after a success.
    public var negativeNotes: [String] {
        negativeUids.map { uid in
            (name(of: uid).map { "\($0)'s" } ?? "Another account's") + " balance is now below zero."
        }
    }

    /// What was reversed and why, as it was sent; nil unless the entry was reversed. `negativeNotes` are warnings and stay
    /// out of its notes.
    public var sentReceipt: Receipt? {
        guard state == .sent, let sentReason else { return nil }
        return Receipt(title: "Entry reversed", amount: row.amount, direction: row.direction == .credit ? .debit : .credit,
                       tone: .correction, lines: Receipt.lines([
                           ("Account", name(of: row.userId)),
                           ("Original entry", row.displayTitle),
                           ("Original date", dateText),
                           ("Reason", sentReason),
                       ]), notes: [matchingEntrySentence].compactMap { $0 })
    }

    // MARK: validation

    private var trimmedReason: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var reasonTooLong: Bool { trimmedReason.utf16.count > Self.maxReasonUnits }

    /// Why this entry cannot be reversed at all, or nil.
    public var unavailableReason: String? { Self.unavailableReason(for: row) }

    public var validationMessage: String? {
        reasonTooLong ? "Keep the reason to \(Self.maxReasonUnits) characters or fewer." : nil
    }

    public var fieldsEnabled: Bool {
        switch state {
        case .editing, .failed: return true
        case .sending, .sent: return false
        }
    }
    public var canSend: Bool { fieldsEnabled && unavailableReason == nil && !trimmedReason.isEmpty && !reasonTooLong }
    /// Not while the call is in flight: the reversal may happen, and closing would hide the outcome.
    /// The history on screen may be out of date: the reversal went through, or its outcome is unknown.
    public var mayHaveChangedTheLedger: Bool { state == .sent || mayHaveBeenSent || earlierAttemptMayExist }
    public var canDismiss: Bool { state != .sending }
    public var needsDismissWarning: Bool {
        (mayHaveBeenSent || earlierAttemptMayExist) && state != .sent && state != .sending
    }

    /// Why the button is disabled, for VoiceOver; nil when it is enabled.
    public var sendDisabledReason: String? {
        if canSend { return nil }
        switch state {
        case .sending: return "Reversing the entry."
        case .sent: return "This entry was reversed."
        case .editing, .failed: break
        }
        if let unavailableReason { return unavailableReason }
        if trimmedReason.isEmpty { return "Say why you are reversing this." }
        return validationMessage
    }

    public var failureMessage: String? {
        if case .failed(let e) = state { return e.message }
        return nil
    }
    public var failureHint: String? {
        if case .failed = state, mayHaveBeenSent { return "Try again will not reverse it twice." }
        return nil
    }
    public var earlierAttemptNote: String? { earlierAttemptMayExist ? Self.earlierAttemptText : nil }

    // MARK: sending

    /// Returns the uids of accounts left below zero (empty when the call did not succeed).
    @discardableResult
    public func send() async -> [String] {
        guard canSend else { return [] }     // also ignores a second send while `.sending`, and any after `.sent`
        let transferId = row.transferId
        let reason = trimmedReason
        let op: BankOperation<[String]>
        if let existing = operation {
            op = existing                    // retry of an unknown outcome, input unchanged
        } else {
            let calls = self.calls
            op = BankOperation<[String]>(delays: retryDelays) { key in
                try await calls.reverseTransaction(key: key, transferId: transferId, reason: reason)
            }
            operation = op
        }
        state = .sending
        do {
            let negative = try await op.send()
            operation = nil
            mayHaveBeenSent = false
            negativeUids = negative
            sentReason = reason
            state = .sent
            return negative
        } catch {
            failures.failed(error, action: "send")
            let e = (error as? BankError) ?? .retryable(code: "unknown", message: "Something went wrong. Please try again.")
            if Self.outcomeIsUnknown(e) {
                mayHaveBeenSent = true       // keep `operation`: the retry must reuse its key
            } else if mayHaveBeenSent && e.saysNothingAboutEarlierAttempt {
                // A sign-in or role refusal of the retry proves nothing about the first attempt: still unknown.
            } else {
                operation = nil              // definite refusal: nothing was reversed
                mayHaveBeenSent = false
            }
            state = .failed(e)
            return []
        }
    }

    private static func outcomeIsUnknown(_ e: BankError) -> Bool {
        switch e {
        case .retryable, .offline: return true
        default: return false
        }
    }
}

extension ReverseModel: Identifiable {
    /// A sheet is presented for one model object.
    public nonisolated var id: ObjectIdentifier { ObjectIdentifier(self) }
}
