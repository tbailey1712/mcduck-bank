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

    /// The owner as the lists hold them now (the balance changes while a sheet is open); the one given at the start until then.
    private var liveOwner: Account? {
        if case .loaded(let all) = requests.items {
            for item in all { if case .withdrawal(let r, let o) = item, r.id == subjectId, let o { return o } }
        }
        if case .loaded(let done) = requests.completed, let o = done.first(where: { $0.id == subjectId })?.owner { return o }
        return owner
    }
    private var name: String { RequestsModel.ownerName(liveOwner) }
    private var amountText: String { request.map { Money.format($0.amount) } ?? "" }

    /// True when undoing or cancelling this request moves money back: an approved request whose entry is not reversed.
    public var movesMoney: Bool {
        guard let request else { return false }
        // The entries, once read, are fresher than the list: an entry reversed since (from Customers) moves nothing.
        if case .loaded(let rows) = entries, rows.contains(where: { $0.reversedBy != nil }) { return false }
        return request.status == .approved && request.reversedByTransferId == nil
    }

    /// The bank will refuse this approval (the balance does not cover it); the sheet says so instead of promising a balance.
    public var approvalWillBeRefused: Bool {
        guard action == .approve, let request, let o = liveOwner else { return false }
        return RequestsModel.exceedsBalance(request, owner: o)
    }

    /// One plain sentence saying what Confirm will do.
    public var consequence: String {
        switch action {
        case .approve:
            guard let request else { return "" }
            if let owner = liveOwner {
                if RequestsModel.exceedsBalance(request, owner: owner) { return RequestsModel.exceedsBalanceText(owner: owner) }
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
        }
        // A cancelled request with no recorded decider says only that it was cancelled, and when: nobody is named.
        if let at = request.decidedAt { out.append(("Decided on", Self.dateText(at))) }
        else if request.status == .cancelled { out.append(("Cancelled", Self.dateText(request.updatedAt))) }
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

    /// Said under the field: the person who asked sees the reason.
    public var reasonNote: String? {
        switch action {
        case .reject: return "The note is saved with the request and sent to the person who asked."
        case .undo, .cancel: return "Recorded and sent to the person who asked."
        default: return nil
        }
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

    /// Approve, reject and the rate actions only make sense while the item is in the waiting list.
    private var isWaitingKind: Bool { action == .approve || action == .reject || action == .approveRate || action == .rejectRate }

    /// Nil while the lists have not loaded (nothing can be said yet).
    private var stillWaiting: Bool? {
        guard case .loaded(let all) = requests.items else { return nil }
        return all.contains { $0.id == subjectId }
    }

    /// Shown instead of letting Confirm do nothing: the item left the list (decided elsewhere, cancelled by its owner, replaced).
    public var unavailableMessage: String? {
        if !isWaitingKind, !isSending, !isDone, case .loaded(let done) = requests.completed, !done.contains(where: { $0.id == subjectId }) {
            return "This request is no longer in the list above. Close this and find it again."
        }
        guard isWaitingKind, !isSending, !isDone, stillWaiting == false else { return nil }
        return change != nil ? "This rate change is no longer waiting." : "This request is no longer waiting."
    }

    public var canConfirm: Bool {
        guard !isSending, !isDone, modelAllows else { return false }
        if isWaitingKind && stillWaiting != true { return false }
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

    /// Sends the action. The sheet closes (`isDone`) only when `RequestsModel` reports that the server accepted it.
    public func confirm() async {
        guard canConfirm else { return }
        isSending = true
        let note = trimmedReason
        // The model reports whether the server accepted the action; that, and nothing inferred, closes the sheet.
        let accepted: Bool
        switch action {
        case .approve: accepted = if let request { await requests.approve(request) } else { false }
        case .reject: accepted = if let request { await requests.reject(request, reason: note) } else { false }
        case .undo: accepted = await requests.undo(subjectId, reason: note)
        case .cancel: accepted = await requests.cancelDecided(subjectId, reason: note)
        case .approveRate: accepted = if let change { await requests.approveRate(change) } else { false }
        case .rejectRate: accepted = if let change { await requests.rejectRate(change) } else { false }
        }
        if let kept = keptReason { text = kept }     // keep what the kept attempt sent
        isSending = false
        if accepted { isDone = true }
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
