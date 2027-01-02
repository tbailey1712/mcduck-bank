import Foundation
import Observation

/// The manager's "Add transaction" sheet (contract 2.8): a deposit, withdrawal, service charge or interest entry posted
/// by hand on any account. It posts money, so a duplicate, a wrong account and a wrong date are the risks, and it follows
/// the send-sheet rules of `RequestWithdrawalModel`:
/// - steps: form, confirmation (`reviewReceipt`), sending, sent or failed; only the confirmation sends, and not in its
///   first moments (`confirm()`), so that a double-click on "Review" cannot also press "Add entry"; "Add another" and
///   "Edit entry" wait as long, so that a stray click does not hide the result;
/// - one `BankOperation` (one key) exists for one account + type + amount + description + date; a retry after an unknown
///   outcome (timeout, offline, unavailable) reuses it, so the server answers a replay and never posts twice;
/// - any edit drops the operation, so changed input goes out under a new key; after a definite refusal it is dropped too
///   (only successes are remembered by the server, so the resend uses a new key);
/// - an attempt whose outcome is unknown and that an edit then abandons is remembered for good: a later success under
///   another key never settles it, so the sheet keeps saying it may also have been added;
/// - nothing is resent automatically; a second `send()` while one is in flight is ignored, and so is any after `.sent`;
/// - the fields lock as soon as the form is left, and "Add another" starts a clean form with a new key.
/// The date is a Central-time calendar day (the bank's day), never the device's.
@MainActor
@Observable
public final class AddTransactionModel {
    public enum Validation: Equatable { case ok, noAccount, empty, badAmount(AmountParseError), descriptionTooLong, badDate }
    public enum Step: Equatable { case form, confirm, sending, sent, failed(BankError) }

    /// What was (or is being) posted; the wording of the confirmation, the result and the notes are built from it.
    struct Attempt: Equatable {
        let uid: String
        let type: EntryType
        let amount: Cents
        let date: String
        /// Trimmed; nil when none is sent.
        let description: String?
    }

    /// The only types a manager may post by hand (`bankfee` and `reversal` are refused by the server).
    public static let types: [EntryType] = [.deposit, .withdrawal, .serviceCharge, .interest]
    /// The server counts JavaScript string length (UTF-16 code units) of the trimmed description.
    public static let maxDescriptionUnits = 500
    /// How long a page is up before the button that sits where the last one was works: longer than the gap of a double-click.
    static let pageDelay = Duration.milliseconds(600)
    public static let dismissWarningText =
        "This entry may or may not have been added. If it was, it shows in the account's history. Check the history before adding again."

    public static func title(_ type: EntryType) -> String {
        switch type {
        case .deposit: return "Deposit"
        case .withdrawal: return "Withdrawal"
        case .serviceCharge: return "Service charge"
        case .interest: return "Interest"
        case .bankfee: return "Bank fee"
        case .reversal: return "Reversal"
        }
    }

    public let accounts: [Account]
    public private(set) var step: Step = .form
    /// True while the CURRENT operation ended with an unknown outcome.
    public private(set) var mayHaveBeenSent = false
    /// The account's balance after the entry, as the server reported it.
    public private(set) var sentBalanceAfter: Cents?
    @ObservationIgnored private var abandoned: [Attempt] = []
    private var abandonedCount = 0                       // observed: bumping it re-renders `earlierAttemptNote`
    private var sentAttempt: Attempt?
    /// This sheet has added an entry, so `accounts` (read when it opened) no longer has the right balances.
    private var hasSent = false

    private var chosenUid: String
    private var chosenType: EntryType = .deposit
    private var amount = ""
    private var text = ""
    private var date: String

    public var uid: String {
        get { chosenUid }
        set { guard fieldsEnabled, newValue != chosenUid else { return }; chosenUid = newValue; inputChanged() }
    }
    public var type: EntryType {
        get { chosenType }
        set { guard fieldsEnabled, newValue != chosenType else { return }; chosenType = newValue; inputChanged() }
    }
    public var amountText: String {
        get { amount }
        set { guard fieldsEnabled, newValue != amount else { return }; amount = newValue; inputChanged() }
    }
    public var description: String {
        get { text }
        set { guard fieldsEnabled, newValue != text else { return }; text = newValue; inputChanged() }
    }
    /// A `YYYY-MM-DD` Central-time day. Starts as today in Central time.
    public var businessDate: String {
        get { date }
        set { guard fieldsEnabled, newValue != date else { return }; date = newValue; inputChanged() }
    }

    @ObservationIgnored private let calls: BankCalling
    @ObservationIgnored private let failures: FailureReporter
    @ObservationIgnored private let houseUid: String?
    @ObservationIgnored private let now: () -> Date
    /// Times the pages; unlike `now` it never jumps with the device's clock.
    @ObservationIgnored private let monotonic: () -> ContinuousClock.Instant
    /// When the confirmation, added or failed page last appeared.
    @ObservationIgnored private var pageSince: ContinuousClock.Instant?
    @ObservationIgnored private let locale: Locale
    @ObservationIgnored private let retryDelays: [TimeInterval]
    @ObservationIgnored private var operation: BankOperation<Cents>?
    @ObservationIgnored private var operationAttempt: Attempt?

    /// `uid` preselects an account (when opened from a customer); otherwise the first one. `houseUid` is the house account,
    /// which a withdrawal also credits. `retryDelays` stay empty in the app: nothing is resent by itself.
    public init(accounts: [Account], uid: String? = nil, houseUid: String? = nil, calls: BankCalling,
                now: @escaping () -> Date = { Date() }, monotonic: @escaping () -> ContinuousClock.Instant = { .now },
                locale: Locale = .current, retryDelays: [TimeInterval] = [],
                reporter: ErrorReporting = NoOpReporter()) {
        self.failures = FailureReporter(screen: "addTransaction", reporter: reporter)
        self.accounts = accounts
        self.chosenUid = uid ?? accounts.first?.id ?? ""
        self.houseUid = houseUid
        self.calls = calls
        self.now = now
        self.monotonic = monotonic
        self.locale = locale
        self.retryDelays = retryDelays
        self.date = CentralDate.today(now: now())
    }

    // MARK: derived

    private var trimmedDescription: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    public var parsedAmount: Cents? {
        if case .success(let c) = Money.parseAmount(amount, locale: locale) { return c }
        return nil
    }

    private func knownName(of uid: String) -> String? {
        guard let a = accounts.first(where: { $0.id == uid }) else { return nil }
        let n = a.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        return n.isEmpty ? a.email : n
    }
    private func name(of uid: String) -> String { knownName(of: uid) ?? "Account" }
    /// An account in the form's list: its name, with its balance while that can still be right.
    public func accountLabel(_ account: Account) -> String {
        let name = name(of: account.id)
        return balancesAreCurrent ? "\(name) (\(Money.format(account.balance)))" : name
    }
    /// The balances in `accounts` were read when the sheet opened. They are not shown once it has added an entry, nor while
    /// an attempt may have gone through.
    private var balancesAreCurrent: Bool {
        _ = abandonedCount
        return !hasSent && !mayHaveBeenSent && abandoned.isEmpty
    }
    /// The chosen account's name.
    public var accountName: String { name(of: chosenUid) }
    private var chosenAccount: Account? { accounts.first { $0.id == chosenUid } }

    public var validation: Validation {
        guard chosenAccount != nil else { return .noAccount }
        if amount.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .empty }
        if case .failure(let e) = Money.parseAmount(amount, locale: locale) { return .badAmount(e) }
        if trimmedDescription.utf16.count > Self.maxDescriptionUnits { return .descriptionTooLong }
        if !CentralDate.isValidBusinessDate(date, now: now()) { return .badDate }
        return .ok
    }

    /// Shown once something is wrong with what was typed: nil while the amount is still empty.
    public var validationMessage: String? {
        switch validation {
        case .ok, .empty: return nil
        case .noAccount: return "Choose an account."
        case .descriptionTooLong: return "Keep the description to \(Self.maxDescriptionUnits) characters or fewer."
        case .badDate:
            let future = date.count == 10 && date > CentralDate.today(now: now())
            return future ? "The date can't be in the future." : "Choose a real date."
        case .badAmount(let e):
            switch e {
            case .empty: return nil
            case .notANumber: return "Enter an amount like 25.00."
            case .notPositive: return "The amount must be more than $0.00."
            case .tooManyDecimals: return "Use at most two decimal places."
            case .tooLarge: return "The most you can add is \(Money.format(Money.maxAmount))."
            }
        }
    }

    /// A plain line, not a block: a debit above what is available is left to the server, which decides and says why.
    public var advisory: String? {
        guard balancesAreCurrent, type == .withdrawal || type == .serviceCharge, let a = chosenAccount, let cents = parsedAmount,
              cents.value > a.available.value else { return nil }
        return "That is more than \(accountName)'s available balance of \(Money.format(a.available)). The bank may refuse it."
    }

    public var fieldsEnabled: Bool { step == .form }
    public var canReview: Bool { step == .form && validation == .ok }
    /// Return on a hardware keyboard goes forward from the form only. The confirmation, "Try again" and "Done" have no
    /// Return key, so a held Return cannot walk Review, Add entry and Done.
    public var returnKeyReviews: Bool { canReview }
    /// Not while the call is in flight: the entry may be posted, and closing would hide the outcome.
    public var canDismiss: Bool { step != .sending }
    public var needsDismissWarning: Bool {
        (mayHaveBeenSent || !abandoned.isEmpty) && step != .sent && step != .sending
    }

    // MARK: wording

    /// What else the entry does: a withdrawal also credits the house account (not when it is the house's own).
    public var confirmationNotes: [String] {
        guard type == .withdrawal, chosenUid != houseUid else { return [] }
        if houseUid == nil {     // not known (yet): hedge rather than say something false for the house's own account
            return ["Unless this is the house account, the same amount is also added to the house account."]
        }
        return ["The same amount is added to the house account."]
    }

    /// "Deposited $25.00 into Robin's account."
    public var successSentence: String {
        guard let a = sentAttempt else { return "" }
        let money = Money.format(a.amount), who = "\(name(of: a.uid))'s account"
        switch a.type {
        case .deposit: return "Deposited \(money) into \(who)."
        case .withdrawal: return "Withdrew \(money) from \(who)."
        case .serviceCharge: return "Charged a \(money) service fee to \(who)."
        case .interest: return "Paid \(money) interest into \(who)."
        case .bankfee, .reversal: return ""
        }
    }

    private static let unconfirmedTitle = "Not confirmed yet"

    /// What the failed page says: the bank's own words for a refusal. After an unknown outcome the key is kept, so the next
    /// tap is a replay the server answers once.
    public var failureMessage: String? {
        guard case .failed(let e) = step else { return nil }
        return mayHaveBeenSent ? "This entry may have been added. Try again is safe: it will not add it twice." : e.message
    }

    /// What VoiceOver says when the failed page appears.
    public var failureAnnouncement: String? {
        guard let message = failureMessage else { return nil }
        return mayHaveBeenSent ? "\(Self.unconfirmedTitle). \(message)" : message
    }

    /// On the form after "Edit entry", while an unknown outcome is open and nothing was changed; an edit puts
    /// `earlierAttemptNote` in its place.
    public var openAttemptNote: String? {
        guard step == .form, mayHaveBeenSent else { return nil }
        return "Your last try may have been added. If you change anything here, it is sent as a new entry."
    }

    private func phrase(_ a: Attempt) -> String {
        let money = Money.format(a.amount), who = "\(name(of: a.uid))'s account"
        switch a.type {
        case .deposit: return "a deposit of \(money) into \(who)"
        case .withdrawal: return "a withdrawal of \(money) from \(who)"
        case .serviceCharge: return "a service charge of \(money) on \(who)"
        case .interest: return "an interest payment of \(money) into \(who)"
        case .bankfee, .reversal: return "an entry of \(money) on \(who)"
        }
    }

    /// A standing note while earlier attempts with an unknown outcome may exist beside this one; stays on the sent screen.
    public var earlierAttemptNote: String? {
        _ = abandonedCount
        switch abandoned.count {
        case 0: return nil
        case 1:
            let a = abandoned[0]
            return "An earlier entry, \(phrase(a)), may also have been added. Check \(name(of: a.uid))'s history before adding again."
        default:
            return "Earlier entries may also have been added: " + abandoned.map(phrase).joined(separator: "; ")
                + ". Check the history of each account before adding again."
        }
    }

    // MARK: receipts

    /// What "Add entry" will post; nil while the amount is not one.
    public var reviewReceipt: Receipt? { formReceipt(title: "Review transaction", notes: confirmationNotes) }

    /// What was posted, as it was sent; nil unless the entry was added.
    public var sentReceipt: Receipt? {
        guard step == .sent, let a = sentAttempt else { return nil }
        return receipt(for: a, balanceAfter: sentBalanceAfter)
    }

    /// What was tried (the fields stay locked after a failure); nil unless it failed. The amount has no sign and no money
    /// colour, so that the page does not look like money moved.
    public var failedReceipt: Receipt? {
        guard case .failed = step else { return nil }
        return formReceipt(title: mayHaveBeenSent ? Self.unconfirmedTitle : "Couldn't add transaction", movesMoney: false, notes: [])
    }

    private var availableText: String? {
        guard balancesAreCurrent else { return nil }
        return chosenAccount.map { Money.format($0.available) }
    }

    private func formReceipt(title: String, movesMoney: Bool = true, notes: [String]) -> Receipt? {
        guard let cents = parsedAmount else { return nil }
        let typed = Attempt(uid: chosenUid, type: chosenType, amount: cents, date: date, description: trimmedDescription)
        return receipt(title, typed, movesMoney: movesMoney, last: ("Available now", availableText), notes: notes)
    }

    func receipt(for sent: Attempt, balanceAfter: Cents?) -> Receipt {
        receipt("Transaction added", sent, last: ("Balance after", balanceAfter.map(Money.format)), notes: [])
    }

    private func receipt(_ title: String, _ a: Attempt, movesMoney: Bool = true, last: (label: String, value: String?),
                         notes: [String]) -> Receipt {
        let direction: Direction?, tone: EntryTone
        switch a.type {
        case .deposit: (direction, tone) = (.credit, .moneyIn)
        case .interest: (direction, tone) = (.credit, .interest)
        case .withdrawal, .serviceCharge, .bankfee: (direction, tone) = (.debit, .moneyOut)
        case .reversal: (direction, tone) = (nil, .correction)     // never posted by hand
        }
        return Receipt(title: title, amount: a.amount, direction: movesMoney ? direction : nil, tone: movesMoney ? tone : .plain,
                       lines: Receipt.lines([
            ("Account", knownName(of: a.uid)),
            ("Type", Self.title(a.type)),
            ("Description", a.description),
            ("Date", DisplayText.longDate(businessDate: a.date) ?? a.date),
            last,
        ]), notes: notes)
    }

    // MARK: steps

    private func inputChanged() {
        if mayHaveBeenSent, let a = operationAttempt {
            abandoned.append(a)                  // the old attempt may exist; this edit will use a new key
            abandonedCount += 1
            mayHaveBeenSent = false
        }
        operation = nil
        operationAttempt = nil
    }

    /// Form to confirmation, when what was typed is good.
    public func review() {
        guard canReview else { return }
        pageSince = monotonic()
        step = .confirm
    }

    public func back() {
        guard step == .confirm else { return }
        step = .form
    }

    /// From a failure back to the form, with what was typed. An operation with an unknown outcome is kept until an edit.
    /// Not in the page's first moments, like `confirm()`.
    public func editEntry() {
        guard case .failed = step, pageHasBeenUp else { return }
        step = .form
    }

    /// After a success: a clean form for the next entry (same account and type), a new key, Central today. Not in the page's
    /// first moments, like `confirm()`.
    public func addAnother() {
        guard step == .sent, pageHasBeenUp else { return }
        amount = ""
        text = ""
        date = CentralDate.today(now: now())
        sentBalanceAfter = nil
        sentAttempt = nil
        operation = nil
        operationAttempt = nil
        mayHaveBeenSent = false
        step = .form
    }

    /// The confirmation's "Add entry". It sits where "Review" was, so it does nothing for the first `pageDelay`: the second
    /// click of a double-click must not post an entry nobody has read.
    public func confirm() async {
        guard step == .confirm, pageHasBeenUp else { return }
        await send()
    }

    private var pageHasBeenUp: Bool { pageSince.map { monotonic() - $0 >= Self.pageDelay } ?? false }

    /// Posts the entry. Only from the confirmation, or "Try again" after an unknown outcome (same key).
    public func send() async {
        switch step {
        case .confirm: break
        case .failed where mayHaveBeenSent: break
        default: return                          // also ignores a second send while `.sending`, and any after `.sent`
        }
        guard validation == .ok, let cents = parsedAmount else { return }
        let description = trimmedDescription.isEmpty ? nil : trimmedDescription
        let attempt = Attempt(uid: chosenUid, type: chosenType, amount: cents, date: date, description: description)
        let op: BankOperation<Cents>
        if let existing = operation {
            op = existing                        // retry of an unknown outcome, input unchanged
        } else {
            let calls = self.calls
            op = BankOperation<Cents>(delays: retryDelays) { key in
                try await calls.adminCreateTransaction(key: key, uid: attempt.uid, type: attempt.type, amount: attempt.amount,
                                                       description: description, businessDate: attempt.date)
            }
            operation = op
            operationAttempt = attempt
        }
        step = .sending
        do {
            sentBalanceAfter = try await op.send()
            sentAttempt = attempt
            hasSent = true
            operation = nil
            operationAttempt = nil
            mayHaveBeenSent = false              // this same operation answered
            pageSince = monotonic()
            step = .sent
        } catch {
            failures.failed(error, action: "send")
            let e = (error as? BankError) ?? .retryable(code: "unknown", message: "Something went wrong. Please try again.")
            if Self.outcomeIsUnknown(e) {
                mayHaveBeenSent = true           // keep `operation`: the retry must reuse its key
            } else if mayHaveBeenSent && e.saysNothingAboutEarlierAttempt {
                // A sign-in or role refusal of the retry proves nothing about the first attempt: still unknown.
            } else {
                operation = nil                  // definite refusal: nothing was posted
                operationAttempt = nil
                mayHaveBeenSent = false          // by this operation; abandoned attempts stay on record
            }
            pageSince = monotonic()
            step = .failed(e)
        }
    }

    private static func outcomeIsUnknown(_ e: BankError) -> Bool {
        switch e {
        case .retryable, .offline: return true
        default: return false
        }
    }
}

extension AddTransactionModel: Identifiable {
    /// A sheet is presented for one model object.
    public nonisolated var id: ObjectIdentifier { ObjectIdentifier(self) }
}
