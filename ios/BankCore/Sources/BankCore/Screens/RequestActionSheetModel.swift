import Foundation
import Observation

/// The detail sheet that every button on the Requests screen opens (Approve, Reject, Undo, Cancel on a withdrawal request;
/// Approve, Reject on a rate proposal). It shows all the detail, one plain sentence saying what Confirm will do, a reason
/// field where one is wanted, and drives the `RequestsModel` action when the manager confirms. Decisions (the words, what is
/// enabled, what counts as done) live here so that the view stays thin; the actual sending, keys and kept attempts stay in
/// `RequestsModel`, which this never changes.
@MainActor
@Observable
public final class RequestActionSheetModel {
    public enum Action: Equatable, Sendable { case approve, reject, undo, cancel, approveRate, rejectRate }

    public let action: Action
    public let request: WithdrawalRequest?
    public let change: RateChange?
    public let owner: Account?
    /// The model the action is sent through.
    @ObservationIgnored private let requests: RequestsModel
    @ObservationIgnored private let reads: BankReading

    /// The entries the request produced (an approved request that has a transfer). `.loaded([])` when there is none.
    public private(set) var entries: Loadable<[LedgerRow]> = .loading
    public private(set) var isSending = false
    /// The server accepted the action: the sheet closes.
    public private(set) var isDone = false
    private var text = ""

    /// A withdrawal request (any of approve, reject, undo, cancel).
    public init(action: Action, request: WithdrawalRequest, owner: Account?, requests: RequestsModel, reads: BankReading) {
        precondition(action != .approveRate && action != .rejectRate, "a withdrawal action")
        self.action = action; self.request = request; self.change = nil; self.owner = owner
        self.requests = requests; self.reads = reads
        if request.transferId == nil { entries = .loaded([]) }
        if let kept = keptReason { text = kept }
    }

    /// A rate proposal (approveRate or rejectRate).
    public init(action: Action, change: RateChange, requests: RequestsModel, reads: BankReading) {
        precondition(action == .approveRate || action == .rejectRate, "a rate action")
        self.action = action; self.request = nil; self.change = change; self.owner = nil
        self.requests = requests; self.reads = reads
        entries = .loaded([])
    }

    /// The id of the request or rate change.
    public var subjectId: String { request?.id ?? change?.id ?? "" }

    // MARK: words

    public var title: String {
        switch action {
        case .approve: return "Approve request"
        case .reject: return "Reject request"
        case .undo: return "Undo request"
        case .cancel: return "Cancel request"
        case .approveRate: return "Approve rate change"
        case .rejectRate: return "Reject rate change"
        }
    }

    private var name: String { RequestsModel.ownerName(owner) }
    private var amountText: String { request.map { Money.format($0.amount) } ?? "" }

    /// True when undoing or cancelling this request moves money back: an approved request whose entry is not reversed.
    public var movesMoney: Bool {
        guard let request else { return false }
        return request.status == .approved && request.reversedByTransferId == nil
    }

    /// One plain sentence saying what Confirm will do.
    public var consequence: String {
        switch action {
        case .approve:
            guard let request else { return "" }
            if let owner {
                let after = Cents(value: owner.balance.value - request.amount.value)
                return "\(name)'s balance goes from \(Money.format(owner.balance)) to \(Money.format(after))."
            }
            return "\(name)'s balance goes down by \(amountText)."
        case .reject:
            return "The request is rejected and \(amountText) is released."
        case .undo:
            return movesMoney ? "\(amountText) goes back to \(name) and the request waits for a decision again."
                              : "The request waits for a decision again and \(amountText) is held."
        case .cancel:
            return movesMoney ? "\(amountText) goes back to \(name) and the request is cancelled."
                              : "The request is marked cancelled."
        case .approveRate:
            guard let change else { return "" }
            return "The rate changes from \(Money.formatPercent(change.currentPercent)) to \(Money.formatPercent(change.proposedPercent))."
        case .rejectRate:
            guard let change else { return "" }
            return "The rate stays at \(Money.formatPercent(change.currentPercent))."
        }
    }

    /// All the detail, label and value, in the order shown.
    public var lines: [(label: String, value: String)] {
        if let change {
            return [("Current rate", Money.formatPercent(change.currentPercent)),
                    ("Proposed rate", Money.formatPercent(change.proposedPercent)),
                    ("Fed rate", Money.formatPercent(change.benchmarkPercent)),
                    ("Fed funds premium", Money.formatPercent(change.premiumPercent))]
        }
        guard let request else { return [] }
        var out: [(label: String, value: String)] = [("Member", name), ("Amount", amountText)]
        let desc = request.description.trimmingCharacters(in: .whitespacesAndNewlines)
        if !desc.isEmpty { out.append(("Description", desc)) }
        out.append(("Asked on", Self.dateText(request.createdAt)))
        out.append(("Status", RequestsModel.statusText(request)))
        if let by = request.decidedBy {
            out.append(("Decided by", requests.accountName(for: by) ?? "The banker"))
        } else if request.status == .cancelled {
            out.append(("Decision", "Cancelled by \(name)"))
        }
        if let at = request.decidedAt { out.append(("Decided on", Self.dateText(at))) }
        if let reason = request.reason?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
            out.append(("Note", reason))
        }
        return out
    }

    private static func dateText(_ date: Date) -> String {
        let day = CentralDate.string(from: date)
        return DisplayText.longDate(businessDate: day) ?? day
    }

    // MARK: the reason

    /// The reason field is shown for reject, undo and cancel.
    public var showsReason: Bool { action == .reject || action == .undo || action == .cancel }
    /// Required for undo and cancel; optional for reject (the server allows none).
    public var needsReason: Bool { action == .undo || action == .cancel }

    /// The reason of an earlier attempt whose outcome is unknown, if one is kept for this action.
    private var keptReason: String? {
        switch action {
        case .undo, .cancel:
            return requests.keptCompletedAction(for: subjectId) == (action == .undo ? .undo : .cancel) ? requests.keptCompletedReason(for: subjectId) : nil
        case .reject:
            return requests.lockedDecision(for: subjectId) == .rejected ? (requests.keptReason(for: subjectId) ?? "") : nil
        default: return nil
        }
    }
    /// After an unknown outcome a retry must send the identical reason (it reuses the key), so the field is locked.
    public var reasonLocked: Bool { keptReason != nil || isSending }

    public var reason: String {
        get { keptReason ?? text }
        set { guard !reasonLocked else { return }; text = newValue }
    }

    private var trimmedReason: String { reason.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// The model's own wording for a too-long reason; shown once the person has typed something.
    public var reasonProblem: String? { showsReason ? RequestsModel.reasonProblem(reason) : nil }

    // MARK: confirming

    /// The model allows this action now (not in flight, not after an unknown outcome of the other action, and so on).
    private var modelAllows: Bool {
        switch action {
        case .approve, .approveRate: return requests.canApprove(subjectId)
        case .reject, .rejectRate: return requests.canReject(subjectId)
        case .undo: return requests.canUndo(subjectId)
        case .cancel: return requests.canCancelDecided(subjectId)
        }
    }

    public var canConfirm: Bool {
        guard !isSending, !isDone, modelAllows else { return false }
        if reasonProblem != nil { return false }
        if needsReason && trimmedReason.isEmpty { return false }
        return true
    }

    /// Dismissal is blocked while a call is out: the outcome must be seen.
    public var canDismiss: Bool { !isSending }

    /// What the server (or the model) said about the latest attempt, verbatim.
    public var error: BankError? {
        guard !isSending, !isDone else { return nil }
        switch action {
        case .undo, .cancel: return requests.completedErrors[subjectId]
        default: return requests.errors[subjectId]
        }
    }

    /// Sends the action. The sheet closes (`isDone`) only when the server accepted it.
    public func confirm() async {
        guard canConfirm else { return }
        isSending = true
        let note = trimmedReason
        switch action {
        case .approve: if let request { await requests.approve(request) }
        case .reject: if let request { await requests.reject(request, reason: note) }
        case .undo: await requests.undo(subjectId, reason: note)
        case .cancel: await requests.cancelDecided(subjectId, reason: note)
        case .approveRate: if let change { await requests.approveRate(change) }
        case .rejectRate: if let change { await requests.rejectRate(change) }
        }
        if let kept = keptReason { text = kept }     // keep what the kept attempt sent
        let failed = error != nil || requests.isStale(subjectId)
        isSending = false
        guard !failed else { return }
        switch action {
        case .undo, .cancel:
            isDone = requests.keptCompletedAction(for: subjectId) == nil
        default:
            isDone = requests.decision(for: subjectId) != nil || !stillWaiting
        }
    }

    private var stillWaiting: Bool {
        if case .loaded(let all) = requests.items { return all.contains { $0.id == subjectId } }
        return true
    }

    // MARK: entries

    /// Loads the ledger entries the request produced. A failure shows a small message and never blocks Confirm.
    public func loadEntries() async {
        guard let request, let transferId = request.transferId else { entries = .loaded([]); return }
        do {
            entries = .loaded(try await reads.rows(uid: request.userId, transferId: transferId))
        } catch {
            entries = .failed((error as? BankError) ?? .retryable(code: "unknown", message: "Something went wrong. Try again."))
        }
    }
}

extension RequestActionSheetModel: Identifiable {
    /// A sheet is presented for one model object.
    public nonisolated var id: ObjectIdentifier { ObjectIdentifier(self) }
}
