import Foundation
import Observation

/// A calendar month in the bank's Central time zone, for statements.
public struct StatementMonth: Hashable, Comparable, Sendable {
    public let year: Int
    public let month: Int
    public init(year: Int, month: Int) { self.year = year; self.month = month }
    public static func < (a: StatementMonth, b: StatementMonth) -> Bool { (a.year, a.month) < (b.year, b.month) }

    /// "December 2026".
    public var title: String {
        DisplayText.monthTitle(businessDate: String(format: "%04d-%02d-01", year, month)) ?? "\(year)-\(month)"
    }
    /// The Central month `now` falls in.
    public static func current(now: Date) -> StatementMonth {
        let day = CentralDate.today(now: now)
        return StatementMonth(year: Int(day.prefix(4)) ?? 2000, month: Int(day.dropFirst(5).prefix(2)) ?? 1)
    }
    public var previous: StatementMonth { month == 1 ? StatementMonth(year: year - 1, month: 12) : StatementMonth(year: year, month: month - 1) }
}

/// How the interest rate is made up: the rate in force, the newest Fed rate the bank knows, and the Fed funds premium in force.
public struct RateBreakdown: Equatable, Sendable {
    public let rate: Decimal
    public let fedRate: Decimal
    public let premium: Decimal
    /// The Fed's effective date for `fedRate` (YYYY-MM-DD), when the bank's private settings carry it.
    public let fedRateDate: String?
    public init(rate: Decimal, fedRate: Decimal, premium: Decimal, fedRateDate: String?) {
        self.rate = rate; self.fedRate = fedRate; self.premium = premium; self.fedRateDate = fedRateDate
    }
    public var rateText: String { Money.formatPercent(rate) }
    public var fedRateText: String { Money.formatPercent(fedRate) }
    public var premiumText: String { Money.formatPercent(premium) }
    /// "As of Nov 25", or nil when no date is known.
    public var fedRateDateText: String? {
        guard let d = fedRateDate, let short = DisplayText.shortDate(businessDate: d) else { return nil }
        return "As of " + short
    }
}

public enum PremiumValidation: Equatable, Sendable { case empty, valid(Decimal), invalid(String) }

/// One account's line in a statements result.
public struct StatementLine: Equatable, Sendable {
    public enum Status: Equatable, Sendable { case sent, skipped, failed }
    public let uid: String
    public let name: String
    public let status: Status
    public let detail: String
    public init(uid: String, name: String, status: Status, detail: String) {
        self.uid = uid; self.name = name; self.status = status; self.detail = detail
    }
}

/// The manager's Settings tab. Four listeners (bank, private settings, accounts, pending rate changes) feed separate
/// sections, and one failing never blanks another: Interest needs bank + private settings + pending changes, Registration
/// needs the bank document, Statements need nothing (accounts only supply names). Each action is one `BankOperation`
/// that keeps its key after an unknown outcome, never resends by itself, and is locked while it runs.
@MainActor
@Observable
public final class SettingsModel {
    public enum Outcome: Equatable, Sendable { case proposed(rateChangeId: String), noChange }

    nonisolated public static let premiumProblemText = "The Fed funds premium must be a number from -20 to 20 with at most two decimals."
    public static let unknownAccountName = "Unknown account"
    /// How many months the picker offers, newest first, starting with the current one.
    public static let monthChoices = 24

    public private(set) var bank: Loadable<Bank> = .loading
    public private(set) var settings: Loadable<BankSettings> = .loading
    public private(set) var accounts: Loadable<[Account]> = .loading
    public private(set) var rateChanges: Loadable<[RateChange]> = .loading

    public private(set) var isProposing = false
    public private(set) var premiumFailure: BankError?
    public private(set) var premiumResultText: String?
    /// True after a proposal was made: the view then offers to open Requests.
    public private(set) var offersRequests = false
    public private(set) var abandonedPremiums: [Decimal] = []

    public private(set) var isChangingRegistration = false
    public private(set) var registrationFailure: BankError?

    public private(set) var isSendingStatements = false
    /// Why Sign out is disabled while a send is out (the accessibility hint).
    public static let signOutBlockedText = "Available when the send finishes."

    /// True while a premium proposal, a registration change or a statements send is waiting for the server.
    public var hasSendInFlight: Bool { isProposing || isChangingRegistration || isSendingStatements }
    /// Signing out mid-send would discard the kept key and the result, so Sign out waits for the send to finish or fail.
    public var canSignOut: Bool { !hasSendInFlight }
    public var signOutBlockedHint: String? { canSignOut ? nil : Self.signOutBlockedText }

    public private(set) var statementsResult: StatementsResult?
    public private(set) var statementsFailure: BankError?
    private var resultFollowedUnknown = false

    public let identity: Identity
    @ObservationIgnored private let reads: BankReading
    @ObservationIgnored private let calls: BankCalling
    @ObservationIgnored private let failures: FailureReporter
    @ObservationIgnored private let locale: Locale
    @ObservationIgnored private let now: () -> Date

    private var _premiumText = ""
    @ObservationIgnored private var premiumTouched = false
    private var _selectedMonth: StatementMonth

    private struct Proposal { let premium: Decimal; let operation: BankOperation<String?> }
    @ObservationIgnored private var proposal: Proposal?
    private struct RegistrationAttempt { let target: Bool; let operation: BankOperation<String?> }
    private var registrationAttempt: RegistrationAttempt?
    private struct StatementAttempt { let month: StatementMonth; let operation: BankOperation<StatementsResult> }
    private var statementAttempt: StatementAttempt?
    private var sentMonths: Set<StatementMonth> = []
    private var unknownMonths: Set<StatementMonth> = []

    private enum Kind: CaseIterable { case bank, settings, accounts, rateChanges }
    @ObservationIgnored private var listeners: [Kind: Listening] = [:]
    @ObservationIgnored private var generations: [Kind: Int] = [:]
    @ObservationIgnored private var started = false

    public init(identity: Identity, reads: BankReading, calls: BankCalling, locale: Locale = .current, now: @escaping () -> Date = Date.init,
                reporter: ErrorReporting = NoOpReporter()) {
        self.failures = FailureReporter(screen: "settings", reporter: reporter)
        self.identity = identity; self.reads = reads; self.calls = calls; self.locale = locale; self.now = now
        _selectedMonth = StatementMonth.current(now: now()).previous
    }

    // MARK: - Listening

    public func start() {
        guard !started else { return }
        started = true
        bank = .loading; settings = .loading; accounts = .loading; rateChanges = .loading
        for kind in Kind.allCases { startListener(kind) }
    }

    public func stop() {
        guard started else { return }
        started = false
        for kind in Kind.allCases { generations[kind, default: 0] += 1 }
        listeners.values.forEach { $0.stop() }
        listeners = [:]
    }

    /// Starts again, from the loading state, only the listeners that failed.
    public func retryFailed() {
        guard started else { return }
        if case .failed = bank { restart(.bank) }
        if case .failed = settings { restart(.settings) }
        if case .failed = accounts { restart(.accounts) }
        if case .failed = rateChanges { restart(.rateChanges) }
    }

    private func restart(_ kind: Kind) {
        generations[kind, default: 0] += 1
        listeners[kind]?.stop()
        switch kind {
        case .bank: bank = .loading
        case .settings: settings = .loading
        case .accounts: accounts = .loading
        case .rateChanges: rateChanges = .loading
        }
        startListener(kind)
    }

    private func startListener(_ kind: Kind) {
        generations[kind, default: 0] += 1
        let gen = generations[kind, default: 0]
        func live(_ me: SettingsModel?) -> SettingsModel? {
            guard let me, me.started, me.generations[kind] == gen else { return nil }
            return me
        }
        switch kind {
        case .bank:
            listeners[kind] = reads.bank { [weak self] v in
                MainActor.assumeIsolated { guard let me = live(self) else { return }; me.failures.failed(v, action: "bank"); me.bank = v; me.bankChanged() }
            }
        case .settings:
            listeners[kind] = reads.settings { [weak self] v in
                MainActor.assumeIsolated { guard let me = live(self) else { return }; me.failures.failed(v, action: "settings"); me.settings = v }
            }
        case .accounts:
            listeners[kind] = reads.accounts { [weak self] v in
                MainActor.assumeIsolated { guard let me = live(self) else { return }; me.failures.failed(v, action: "accounts"); me.accounts = v }
            }
        case .rateChanges:
            listeners[kind] = reads.pendingRateChanges { [weak self] v in
                MainActor.assumeIsolated { guard let me = live(self) else { return }; me.failures.failed(v, action: "rateChanges"); me.rateChanges = v }
            }
        }
    }

    private func bankChanged() {
        guard case .loaded(let b) = bank else { return }
        if !premiumTouched { _premiumText = Self.formatPremium(b.premiumPercent, locale: locale) }
        // The bank document now shows the value an unconfirmed registration change asked for: the outcome is known.
        if let a = registrationAttempt, a.target == b.allowNewUsers, !isChangingRegistration {
            registrationAttempt = nil
            registrationFailure = nil
        }
    }

    // MARK: - Interest

    /// Rate, newest Fed rate and premium; `.loaded` only when the bank, the private settings and the pending changes have all
    /// delivered (the Fed rate comes from the settings, or the pending change, or the bank, in the server's order).
    public var interest: Loadable<RateBreakdown> {
        if case .failed(let e) = bank { return .failed(e) }
        if case .failed(let e) = settings { return .failed(e) }
        if case .failed(let e) = rateChanges { return .failed(e) }
        guard case .loaded(let b) = bank, case .loaded(let s) = settings, case .loaded = rateChanges else { return .loading }
        // The server uses the newest figure only when it is not negative and its date is a real YYYY-MM-DD (rates.js readLatest).
        if let latest = s.latestBenchmarkPercent, latest >= 0, let date = s.latestBenchmarkDate,
           date.range(of: "^[0-9]{4}-[0-9]{2}-[0-9]{2}$", options: .regularExpression) != nil {
            return .loaded(RateBreakdown(rate: b.ratePercent, fedRate: latest, premium: b.premiumPercent, fedRateDate: date))
        }
        let fed = pendingChange?.benchmarkPercent ?? b.benchmarkPercent
        return .loaded(RateBreakdown(rate: b.ratePercent, fedRate: fed, premium: b.premiumPercent, fedRateDate: nil))
    }

    public var rateBreakdown: RateBreakdown? {
        if case .loaded(let b) = interest { return b }
        return nil
    }

    public var pendingChange: RateChange? {
        if case .loaded(let all) = rateChanges { return all.first { $0.status == .pending } }
        return nil
    }

    /// "A change to 2.25% is waiting for approval in Requests."
    public var pendingChangeText: String? {
        guard let c = pendingChange else { return nil }
        return "A change to \(Money.formatPercent(c.proposedPercent)) is waiting for approval in Requests."
    }

    // MARK: - The premium field

    public var premiumText: String {
        get { _premiumText }
        set {
            guard newValue != _premiumText else { return }
            _premiumText = newValue
            premiumTouched = true
            premiumResultText = nil
            premiumFailure = nil
            offersRequests = false
            if let p = proposal, premiumValidation != .valid(p.premium) {
                abandonedPremiums.append(p.premium)   // it had an unknown outcome: it may still have gone through
                proposal = nil
            }
        }
    }

    public var premiumValidation: PremiumValidation { Self.parsePremium(_premiumText, locale: locale) }

    /// The typed premium is the one in force, compared as numbers ("-2.140" is "-2.14").
    public var premiumIsInForce: Bool {
        guard case .valid(let p) = premiumValidation, case .loaded(let b) = bank else { return false }
        return p == b.premiumPercent
    }

    /// What the server will do with the typed premium (rates.js `writeProposal`), judged from the same inputs: the newest Fed
    /// figure, the rate and premium in force, and the waiting change. Rounded to hundredths, as the server rounds to basis points.
    public enum ProposalCase: Equatable, Sendable {
        /// The resulting rate and the premium are both what is in force: nothing is proposed, a waiting change is cancelled.
        case noChange
        /// Identical to the change already waiting (same Fed figure, premium and rate): nothing new, nothing replaced.
        case sameAsWaiting
        /// A new change; a waiting one, if any, is replaced.
        case newChange
    }

    public var proposalCase: ProposalCase? {
        guard case .valid(let p) = premiumValidation, case .loaded(let b) = bank, let fed = rateBreakdown?.fedRate else { return nil }
        let proposed = max(0, Self.hundredths(fed + p))
        if proposed == Self.hundredths(b.ratePercent) && p == Self.hundredths(b.premiumPercent) { return .noChange }
        if let c = pendingChange, Self.hundredths(c.benchmarkPercent) == Self.hundredths(fed), Self.hundredths(c.premiumPercent) == p,
           Self.hundredths(c.proposedPercent) == proposed { return .sameAsWaiting }
        return .newChange
    }

    private static func hundredths(_ d: Decimal) -> Decimal {
        var value = d, rounded = Decimal()
        NSDecimalRound(&rounded, &value, 2, .plain)
        return rounded
    }

    /// A new change would replace the one that is waiting.
    public var proposalReplacesAChange: Bool { pendingChange != nil && proposalCase == .newChange }

    /// Proposing would cancel or replace a waiting change, so the manager is asked first.
    public var proposalNeedsConfirmation: Bool { pendingChange != nil && proposalCase != .sameAsWaiting && proposalCase != nil }

    /// Propose may be tapped: valid, the figures loaded, nothing in flight, and the server would do something (a new change,
    /// or cancel the waiting one). Never disabled while the preview shows a rate the server would accept as new.
    public var canPropose: Bool {
        guard !isProposing, let kind = proposalCase else { return false }
        if kind == .noChange { return pendingChange != nil }
        return true
    }

    /// The problem with the typed text, or nil (also nil for an empty field).
    public var premiumProblem: String? {
        if case .invalid(let m) = premiumValidation { return m }
        return nil
    }

    /// "Fed 4.14% + premium -1.89% = 2.25% a year"
    public var previewText: String? {
        guard case .valid(let p) = premiumValidation, let b = rateBreakdown else { return nil }
        let sum = b.fedRate + p
        let floored = sum < 0
        var text = "Fed \(Money.formatPercent(b.fedRate)) + premium \(Money.formatPercent(p)) = \(Money.formatPercent(floored ? 0 : sum)) a year"
        if floored { text += " (a rate never goes below 0)" }
        return text
    }

    /// The confirmation question for Propose, true to what the server will do.
    public var proposeQuestion: String {
        guard case .valid(let p) = premiumValidation, let kind = proposalCase else { return "" }
        var text = "Propose a Fed funds premium of \(Money.formatPercent(p))?"
        guard let c = pendingChange else { return text }
        let rate = Money.formatPercent(c.proposedPercent)
        switch kind {
        case .newChange: text += " This replaces the change to \(rate) that is waiting for approval."
        case .noChange:
            text += " That leaves the rate and the premium as they are, so nothing new is proposed and the change to \(rate) that is waiting for approval is cancelled."
        case .sameAsWaiting: text += " That is the change to \(rate) that is already waiting for approval."
        }
        return text
    }

    public var premiumFailureText: String? {
        guard let e = premiumFailure else { return nil }
        if proposal != nil {
            return "We could not confirm that the proposal reached the bank. Trying again with the same figure will not create a second proposal."
        }
        return e.message
    }

    /// Shown while an earlier, unconfirmed proposal of another figure may still have gone through.
    public var earlierProposalNote: String? {
        guard !abandonedPremiums.isEmpty else { return nil }
        let list = abandonedPremiums.map { Money.formatPercent($0) }.joined(separator: " and ")
        return "An earlier proposal of \(list) may also have reached the bank. Check Requests."
    }

    /// Sends the premium. Returns nil when nothing was sent (invalid text, figures not loaded, a call already out) or the call failed.
    public func proposePremium() async -> Outcome? {
        guard !isProposing, rateBreakdown != nil, case .valid(let p) = premiumValidation else { return nil }
        let preview = rateBreakdown.map { max(0, $0.fedRate + p) }
        let hadPending = pendingChange != nil
        let proposalCaseAtTap = proposalCase
        let waitingId = pendingChange?.id
        let retrying = proposal?.premium == p
        let attempt: Proposal
        if let kept = proposal, kept.premium == p {
            attempt = kept
        } else {
            let calls = self.calls
            attempt = Proposal(premium: p, operation: BankOperation<String?>(delays: []) { key in
                try await calls.updateBankSettings(key: key, premiumPercent: p, allowNewUsers: nil)
            })
        }
        proposal = nil
        isProposing = true
        premiumFailure = nil
        premiumResultText = nil
        offersRequests = false
        defer { isProposing = false }
        do {
            let id = try await attempt.operation.send()
            abandonedPremiums = []     // this answer settles what the bank holds now
            if let id, id == waitingId, proposalCaseAtTap == .sameAsWaiting {
                premiumResultText = "That change is already waiting for approval in Requests. Nothing new was proposed."
                offersRequests = true
                return .proposed(rateChangeId: id)
            }
            if let id {
                let rate = preview.map { Money.formatPercent($0) } ?? "the new rate"
                premiumResultText = "Proposed a Fed funds premium of \(Money.formatPercent(p)), a rate of \(rate) a year. It is waiting for your approval in Requests."
                offersRequests = true
                return .proposed(rateChangeId: id)
            }
            var text = "Nothing to approve: the premium is already \(Money.formatPercent(p))."
            if hadPending { text += " The change that was waiting for approval was cancelled." }
            premiumResultText = text
            return .noChange
        } catch {
            failures.failed(error, action: "premium")
            let e = (error as? BankError) ?? .retryable(code: "unknown", message: "Something went wrong. Try again.")
            switch e {
            case .retryable, .offline: proposal = attempt
            default:
                if retrying && e.saysNothingAboutEarlierAttempt { proposal = attempt }
            }
            premiumFailure = e
            return nil
        }
    }

    // MARK: - Registration

    /// What the bank document says; nil until it has loaded. The switch shows this, never the value being asked for.
    public var registrationOpen: Bool? {
        if case .loaded(let b) = bank { return b.allowNewUsers }
        return nil
    }

    public static func registrationQuestion(opening: Bool) -> String {
        opening
            ? "Open registration? Anyone who signs in with Google can create an account."
            : "Close registration? People who sign in with Google for the first time will not get an account. Existing accounts are not affected."
    }

    public var registrationOutcomeUnknown: Bool { registrationAttempt != nil && !isChangingRegistration }

    public var registrationFailureText: String? {
        guard let e = registrationFailure else { return nil }
        if registrationOutcomeUnknown {
            return "We could not confirm that registration was changed. The switch shows what the bank says now. Trying again uses the same request, so it cannot be applied twice."
        }
        return e.message
    }

    /// Sends only `allowNewUsers`. Does nothing when the bank already shows that value or a change is out.
    public func setRegistration(_ open: Bool) async {
        guard !isChangingRegistration, case .loaded(let b) = bank, b.allowNewUsers != open else { return }
        let retrying = registrationAttempt?.target == open
        let attempt: RegistrationAttempt
        if let kept = registrationAttempt, kept.target == open {
            attempt = kept
        } else {
            let calls = self.calls
            attempt = RegistrationAttempt(target: open, operation: BankOperation<String?>(delays: []) { key in
                try await calls.updateBankSettings(key: key, premiumPercent: nil, allowNewUsers: open)
            })
        }
        registrationAttempt = nil
        isChangingRegistration = true
        registrationFailure = nil
        defer { isChangingRegistration = false }
        do {
            _ = try await attempt.operation.send()
        } catch {
            failures.failed(error, action: "registration")
            let e = (error as? BankError) ?? .retryable(code: "unknown", message: "Something went wrong. Try again.")
            switch e {
            case .retryable, .offline: registrationAttempt = attempt
            default:
                if retrying && e.saysNothingAboutEarlierAttempt { registrationAttempt = attempt }
            }
            registrationFailure = e
        }
    }

    // MARK: - Statements

    public var currentMonth: StatementMonth { StatementMonth.current(now: now()) }

    /// The current Central month first, then back `monthChoices - 1` months. Later months are refused by the server.
    public var statementMonths: [StatementMonth] {
        var all: [StatementMonth] = []
        var m = currentMonth
        for _ in 0..<Self.monthChoices { all.append(m); m = m.previous }
        return all
    }

    public var selectedMonth: StatementMonth {
        get { _selectedMonth }
        set {
            guard canChooseMonth, statementMonths.contains(newValue), newValue != _selectedMonth else { return }
            _selectedMonth = newValue
            // A result or a message belongs to the month it was for; it must not sit under another month.
            statementsResult = nil
            statementsFailure = nil
        }
    }

    /// Locked while a send is out and while an unconfirmed send is kept (it belongs to one month).
    public var canChooseMonth: Bool { !isSendingStatements && statementAttempt == nil }
    public var canSendStatements: Bool { !isSendingStatements }
    public var statementsOutcomeUnknown: Bool { statementAttempt != nil }

    /// "Send December 2026 statements to everyone with an email address?" It always says that this emails everyone again:
    /// the bank sends each month's statements by itself on the 1st, and this screen cannot know about sends from other
    /// devices or earlier sessions.
    public var sendQuestion: String {
        let month = _selectedMonth
        var text = "Send \(month.title) statements to everyone with an email address?"
        if month == currentMonth { text += " This month is not over, so each statement covers entries so far." }
        text += " This emails everyone again, including anyone who already has this statement."
        if month != currentMonth { text += " The bank also emails each month's statements by itself on the 1st." }
        if sentMonths.contains(month) {
            text += " You also sent them from this screen earlier."
        } else if unknownMonths.contains(month) {
            text += " An earlier try may already have been sent."
        }
        return text
    }

    /// The month the shown result is for ("December 2026"), from the result itself.
    public var statementsResultTitle: String? {
        statementsResult.map { StatementMonth(year: $0.year, month: $0.month).title }
    }

    public var statementsSummary: String? {
        guard let r = statementsResult, !r.alreadyRequested, let title = statementsResultTitle else { return nil }
        return "\(title): \(r.sent) sent, \(r.skipped) skipped, \(r.failed.count) failed"
    }

    public var statementsReplayText: String? {
        guard let r = statementsResult, r.alreadyRequested else { return nil }
        let title = StatementMonth(year: r.year, month: r.month).title
        var text = "Statements for \(title) were already requested. Nothing was sent again."
        if resultFollowedUnknown {
            text += " The earlier try did reach the bank, so some statements may have been sent. If you are not sure, check with the people concerned, or start a new request to email everyone again."
        }
        return text
    }

    public var statementsFailureText: String? {
        guard let e = statementsFailure else { return nil }
        if statementAttempt != nil {
            let title = _selectedMonth.title
            var text = "We could not confirm that the \(title) statements were sent. Some may have been sent. Trying again with the same request will not send anyone a second copy, and sends nothing if the first try arrived. To email everyone again, start a new request."
            if !e.isRetryable && e != .offline { text = e.message + " " + text }
            return text
        }
        return e.message
    }

    /// Each account of the last result, sent first, then skipped, then failed, by name. Names come from the accounts listener.
    public var statementLines: [StatementLine] {
        guard let r = statementsResult, !r.alreadyRequested else { return [] }
        let names: [String: String]
        if case .loaded(let all) = accounts {
            names = Dictionary(all.map { ($0.id, RequestsModel.ownerName($0)) }, uniquingKeysWith: { a, _ in a })
        } else { names = [:] }
        func name(_ uid: String) -> String { names[uid] ?? Self.unknownAccountName }
        var lines: [StatementLine] = []
        if r.sentUids.count == r.sent {
            lines += r.sentUids.map { StatementLine(uid: $0, name: name($0), status: .sent, detail: "Sent") }
        }
        if r.skippedUids.count == r.skipped {
            lines += r.skippedUids.map { StatementLine(uid: $0, name: name($0), status: .skipped, detail: "Skipped, no email address") }
        }
        lines += r.failed.map { StatementLine(uid: $0.uid, name: name($0.uid), status: .failed, detail: "Failed, " + Self.failureReason($0.code)) }
        let rank: [StatementLine.Status: Int] = [.sent: 0, .skipped: 1, .failed: 2]
        return lines.sorted { (rank[$0.status]!, $0.name, $0.uid) < (rank[$1.status]!, $1.name, $1.uid) }
    }

    /// A plain reason for a failure code the server gave (contract 2.12).
    public static func failureReason(_ code: String) -> String {
        switch code {
        case "email/timeout": return "the email service timed out"
        case "email/network": return "the email service could not be reached"
        case "email/not-configured": return "email is not set up on the server"
        case "internal": return "the statement could not be built"
        case "unknown": return "something went wrong"
        default:
            if code.hasPrefix("email/http-"), let n = Int(code.dropFirst("email/http-".count)) { return "the email service refused it (code \(n))" }
            return "something went wrong (\(code))"
        }
    }

    /// Sends statements for the chosen month to everyone. After an unconfirmed attempt, calling this again is "Try again":
    /// the same request (same key). It is never repeated automatically.
    public func sendStatements() async {
        guard !isSendingStatements else { return }
        let month = _selectedMonth
        let retrying = statementAttempt?.month == month
        let attempt: StatementAttempt
        if let kept = statementAttempt, kept.month == month {
            attempt = kept
        } else {
            let calls = self.calls
            attempt = StatementAttempt(month: month, operation: BankOperation<StatementsResult>(delays: []) { key in
                try await calls.sendStatements(key: key, uid: nil, year: month.year, month: month.month)
            })
        }
        statementAttempt = nil
        isSendingStatements = true
        statementsFailure = nil
        statementsResult = nil
        defer { isSendingStatements = false }
        do {
            let r = try await attempt.operation.send()
            if r.alreadyRequested { unknownMonths.insert(month) } else { sentMonths.insert(month) }
            resultFollowedUnknown = retrying && r.alreadyRequested
            if retrying && !r.alreadyRequested { unknownMonths.remove(month) }
            statementsResult = r
        } catch {
            failures.failed(error, action: "statements")
            let e = (error as? BankError) ?? .retryable(code: "unknown", message: "Something went wrong. Try again.")
            switch e {
            case .retryable, .offline:
                statementAttempt = attempt; unknownMonths.insert(month)
            default:
                if retrying && e.saysNothingAboutEarlierAttempt { statementAttempt = attempt }
            }
            statementsFailure = e
        }
    }

    /// Gives up an unconfirmed send so the next one is a new request: it emails everyone again.
    public func startNewStatementsRequest() {
        guard !isSendingStatements else { return }
        statementAttempt = nil
        statementsFailure = nil
    }

    // MARK: - Parsing and formatting

    /// Parses a typed premium exactly (no floating point), with the locale's decimal separator, "-" or the minus sign.
    nonisolated public static func parsePremium(_ text: String, locale: Locale) -> PremiumValidation {
        // Locales such as Hebrew, Arabic and Persian put direction marks (format characters) around a number.
        var plain = String.UnicodeScalarView()
        plain.append(contentsOf: text.unicodeScalars.filter { $0.properties.generalCategory != .format })
        let trimmed = String(plain).trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return .empty }
        let bad = PremiumValidation.invalid(premiumProblemText)
        var chars = Substring(trimmed)
        var negative = false
        if let f = chars.first, f == "-" || f == "\u{2212}" { negative = true; chars = chars.dropFirst() }
        var separator: Character = "."
        if let s = locale.decimalSeparator, s.count == 1, let c = s.first { separator = c }
        let parts = chars.split(separator: separator, maxSplits: .max, omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return bad }
        func digits(_ s: Substring) -> String? {
            var out = ""
            for u in s.unicodeScalars {
                guard u.properties.numericType == .decimal, let v = Character(u).wholeNumberValue else { return nil }
                out.append(String(v))
            }
            return out
        }
        guard let whole = digits(parts[0]), let fraction = parts.count == 2 ? digits(parts[1]) : "" else { return bad }
        if whole.isEmpty && fraction.isEmpty { return bad }
        if fraction.count > 2 || whole.drop(while: { $0 == "0" }).count > 2 { return bad }
        let ascii = (negative ? "-" : "") + (whole.isEmpty ? "0" : whole) + (fraction.isEmpty ? "" : "." + fraction)
        guard let value = Decimal(string: ascii, locale: Locale(identifier: "en_US_POSIX")) else { return bad }
        guard value >= -20, value <= 20 else { return bad }
        return .valid(value)
    }

    /// "-2.14" in the locale's separator, always two decimals, no grouping.
    nonisolated public static func formatPremium(_ value: Decimal, locale: Locale) -> String {
        let f = NumberFormatter()
        f.locale = locale
        f.numberStyle = .decimal
        f.usesGroupingSeparator = false
        f.minimumFractionDigits = 2
        f.maximumFractionDigits = 2
        return f.string(from: value as NSDecimalNumber) ?? "\(value)"
    }
}
