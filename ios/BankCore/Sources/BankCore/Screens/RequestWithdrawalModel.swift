import Foundation
import Observation

/// The "Request withdrawal" sheet (contract 2.4). It sends money requests, so:
/// - one `BankOperation` (one key) exists for one amount + description; a retry after a failure whose outcome is unknown
///   (timeout, offline, unavailable) reuses it, so the server answers the replay and never makes two requests;
/// - any edit discards the operation, so changed input always goes out under a new key;
/// - after a definite refusal the operation is dropped too. Contract 2.1: only successes are remembered, so a refused key
///   is not recorded and nothing waits behind it; a new key can never meet a stored request, so the resend uses one;
/// - a second `send()` while one is in flight is ignored, and so is any `send()` after `.sent`.
@MainActor
@Observable
public final class RequestWithdrawalModel {
    public enum Validation: Equatable {
        case ok, empty, badAmount(AmountParseError), aboveAvailable, descriptionMissing, descriptionTooLong
    }
    public enum State: Equatable { case editing, sending, sent, failed(BankError) }

    /// The server counts JavaScript string length (UTF-16 code units) of the trimmed text.
    public static let maxDescriptionUnits = 500
    public static let dismissWarningText =
        "Your request may or may not have been sent. If it was, it will show in Pending on Home."

    public let available: Cents
    public private(set) var state: State = .editing
    /// True once an attempt ended with an unknown outcome and nothing since has settled it. An edit does not clear it:
    /// the earlier attempt may still have been created.
    public private(set) var mayHaveBeenSent = false

    private var amount = ""
    private var text = ""

    /// Edits are ignored unless `fieldsEnabled`. Any real change drops the operation, and the error shown for the old input.
    public var amountText: String {
        get { amount }
        set {
            guard fieldsEnabled, newValue != amount else { return }
            amount = newValue
            inputChanged()
        }
    }
    public var description: String {
        get { text }
        set {
            guard fieldsEnabled, newValue != text else { return }
            text = newValue
            inputChanged()
        }
    }

    @ObservationIgnored private let calls: BankCalling
    @ObservationIgnored private let locale: Locale
    @ObservationIgnored private let retryDelays: [TimeInterval]
    @ObservationIgnored private var operation: BankOperation<String>?

    /// `retryDelays` are the operation's own pauses between automatic retries of one send (same key each time).
    public init(available: Cents, calls: BankCalling, locale: Locale = .current,
                retryDelays: [TimeInterval] = BankOperation<String>.defaultDelays) {
        self.available = available
        self.calls = calls
        self.locale = locale
        self.retryDelays = retryDelays
    }

    // MARK: derived

    private var trimmedDescription: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    public var parsedAmount: Cents? {
        if case .success(let c) = Money.parseAmount(amount, locale: locale) { return c }
        return nil
    }

    public var validation: Validation {
        if amount.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .empty }
        switch Money.parseAmount(amount, locale: locale) {
        case .failure(let e): return .badAmount(e)
        case .success(let c):
            if c.value > available.value { return .aboveAvailable }     // cents against cents
        }
        let d = trimmedDescription
        if d.isEmpty { return .descriptionMissing }
        if d.utf16.count > Self.maxDescriptionUnits { return .descriptionTooLong }
        return .ok
    }

    /// Shown only once something is wrong with what was typed: nil while the amount is empty and for a missing description.
    public var validationMessage: String? {
        switch validation {
        case .ok, .empty, .descriptionMissing: return nil
        case .aboveAvailable: return "That's more than your \(Money.format(available)) available balance."
        case .descriptionTooLong: return "Keep it to \(Self.maxDescriptionUnits) characters or fewer."
        case .badAmount(let e):
            switch e {
            case .empty: return nil
            case .notANumber: return "Enter an amount like 20.00."
            case .notPositive: return "The amount must be more than $0.00."
            case .tooManyDecimals: return "Use at most two decimal places."
            case .tooLarge: return "The most you can request is \(Money.format(Money.maxAmount))."
            }
        }
    }

    /// The server's own words after a refusal or failure.
    public var failureMessage: String? {
        if case .failed(let e) = state { return e.message }
        return nil
    }

    public var fieldsEnabled: Bool {
        switch state {
        case .editing, .failed: return true
        case .sending, .sent: return false
        }
    }
    public var canSend: Bool { fieldsEnabled && validation == .ok }
    /// Not while the call is in flight: the request may be created, and closing would hide the outcome.
    public var canDismiss: Bool { state != .sending }
    /// Closing now should first say the request may or may not have been sent.
    public var needsDismissWarning: Bool { mayHaveBeenSent && state != .sent && state != .sending }

    /// Why the send button is disabled, for VoiceOver; nil when it is enabled.
    public var sendDisabledReason: String? {
        if canSend { return nil }
        switch state {
        case .sending: return "Sending your request."
        case .sent: return "Your request was sent."
        case .editing, .failed: break
        }
        switch validation {
        case .empty: return "Enter an amount."
        case .descriptionMissing: return "Say what it's for."
        default: return validationMessage
        }
    }

    // MARK: actions

    private func inputChanged() {
        operation = nil
        if case .failed = state { state = .editing }
    }

    public func send() async {
        guard canSend, let cents = parsedAmount else { return }   // also ignores a second send while `.sending`, and any after `.sent`
        let description = trimmedDescription
        let op: BankOperation<String>
        if let existing = operation {
            op = existing                                          // retry of an unknown outcome, input unchanged
        } else {
            let calls = self.calls
            op = BankOperation<String>(delays: retryDelays) { key in
                try await calls.createWithdrawalRequest(key: key, amount: cents, description: description)
            }
            operation = op
        }
        state = .sending
        do {
            _ = try await op.send()
            operation = nil
            mayHaveBeenSent = false
            state = .sent
        } catch {
            let e = (error as? BankError) ?? .retryable(code: "unknown", message: "Something went wrong. Please try again.")
            if Self.outcomeIsUnknown(e) {
                mayHaveBeenSent = true                             // keep `operation`: the retry must reuse its key
            } else {
                operation = nil                                    // definite refusal: nothing was created
            }
            state = .failed(e)
        }
    }

    private static func outcomeIsUnknown(_ e: BankError) -> Bool {
        switch e {
        case .retryable, .offline: return true
        default: return false
        }
    }
}
