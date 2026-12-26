import Foundation
import Observation

/// The "Interest bearing account" switch on a customer's screen. It shows what the account says (read through
/// `CustomersModel`), never the value being asked for, keeps its request key after an unknown outcome, and is locked while a
/// change is out. The house account is never changed.
@MainActor
@Observable
public final class InterestFlagModel {
    public static let label = "Interest bearing account"
    public static let houseNote = "The house account does not earn interest."

    public private(set) var isChanging = false
    private var failure: BankError?

    private struct Attempt { let target: Bool; let operation: BankOperation<Void> }
    private var attempt: Attempt?

    public let uid: String
    @ObservationIgnored private let customers: CustomersModel
    @ObservationIgnored private let calls: BankCalling
    @ObservationIgnored private let failures: FailureReporter

    public init(uid: String, customers: CustomersModel, calls: BankCalling, reporter: ErrorReporting = NoOpReporter()) {
        self.uid = uid; self.customers = customers; self.calls = calls
        self.failures = FailureReporter(screen: "customer", reporter: reporter)
        customers.observeAccounts { [weak self] in
            guard let self else { return false }
            self.dropSettledAttempt()
            return true
        }
    }

    /// The account shows what an unconfirmed attempt asked for: its outcome is known and its key is spent, so a later
    /// change, even to the same value, must use a new key.
    private func dropSettledAttempt() {
        if let a = attempt, !isChanging, a.target == isOn { attempt = nil; failure = nil }
    }

    private var account: Account? { customers.accounts.first { $0.id == uid } }

    /// What the account says; nil until the accounts have loaded. Never the value being asked for.
    public var isOn: Bool? { account?.interestBearing }

    public var isHouse: Bool { customers.houseUid == uid }

    /// False for the house account, while a change is out, and until the account and the house account's uid have loaded.
    public var canChange: Bool { customers.houseUid != nil && !isHouse && !isChanging && account != nil }

    /// A change may have been saved, and the account does not yet show it.
    public var outcomeUnknown: Bool {
        guard let a = attempt, !isChanging else { return false }
        return isOn != a.target
    }

    public var failureText: String? {
        guard let e = failure else { return nil }
        if attempt != nil {
            // The account now shows the value asked for: nothing is left to say.
            if !outcomeUnknown { return nil }
            return "We could not confirm that the change was saved. The switch shows what the bank says now. Trying again uses the same request, so it cannot be applied twice."
        }
        return e.message
    }

    public func question(turningOn: Bool) -> String {
        let name = displayName
        return turningOn
            ? "Pay interest to \(name)? The account is paid with everyone else on the 1st of each month."
            : "Stop paying interest to \(name)? The account is skipped on the 1st of each month until this is turned back on. Interest already paid stays."
    }

    /// The display name, or the email when the name is empty, as the Customers list shows it.
    private var displayName: String {
        guard let a = account else { return "this account" }
        let n = a.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return n.isEmpty ? a.email : n
    }

    /// Does nothing for the house account, when the account already shows that value, or while a change is out.
    public func set(_ on: Bool) async {
        guard canChange else { return }
        // The account shows what an earlier, unconfirmed attempt asked for: that outcome is known and its key is spent.
        dropSettledAttempt()
        guard isOn != on else { return }
        let retrying = attempt?.target == on
        let current: Attempt
        if let kept = attempt, kept.target == on {
            current = kept
        } else {
            let calls = self.calls, uid = self.uid
            current = Attempt(target: on, operation: BankOperation<Void>(delays: []) { key in
                try await calls.setInterestBearing(key: key, uid: uid, interestBearing: on)
            })
        }
        attempt = nil
        isChanging = true
        failure = nil
        do {
            try await current.operation.send()
        } catch {
            failures.failed(error, action: "interest")
            let e = (error as? BankError) ?? .retryable(code: "unknown", message: "Something went wrong. Try again.")
            switch e {
            case .retryable, .offline: attempt = current
            default:
                if retrying && e.saysNothingAboutEarlierAttempt { attempt = current }
            }
            failure = e
        }
        isChanging = false
        // The account may have shown the asked-for value while the call was out; then the outcome is known.
        dropSettledAttempt()
    }
}
