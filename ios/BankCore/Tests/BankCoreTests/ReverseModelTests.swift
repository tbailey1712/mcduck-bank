import XCTest
@testable import BankCore

@MainActor
final class ReverseModelTests: XCTestCase {
    private func account(_ id: String, _ name: String) -> Account {
        Account(id: id, displayName: name, email: "\(id)@example.com", balance: Cents(value: 0), held: Cents(value: 0))
    }
    private var accounts: [Account] { [account("member-1", "Robin"), account("member-2", "Sam"), account("manager-1", "Pat")] }

    /// Row id and transfer id differ on purpose: the server wants the transfer id.
    private func row(type: EntryType = .withdrawal, uid: String = "member-1", cents: Int = 1_500, direction: Direction = .debit,
                     reverses: String? = nil, reversedBy: String? = nil, id: String = "key-9_0", transferId: String = "key-9",
                     requestId: String? = nil) -> LedgerRow {
        LedgerRow(id: id, userId: uid, amount: Cents(value: cents), direction: direction, type: type, rawType: type.rawValue,
                  description: "Books", timestamp: Date(timeIntervalSince1970: 1_700_000_000), businessDate: "2026-11-20",
                  transferId: transferId, balanceAfter: nil, requestId: requestId, reverses: reverses, reversedBy: reversedBy)
    }
    private func make(_ r: LedgerRow? = nil, houseUid: String? = "manager-1") -> (ReverseModel, FakeBankCalling) {
        let calls = FakeBankCalling()
        return (ReverseModel(row: r ?? row(), calls: calls, accounts: accounts, houseUid: houseUid), calls)
    }
    private func reversals(_ c: FakeBankCalling) -> [(key: OperationKey, transferId: String, reason: String)] {
        c.calls.compactMap { if case .reverseTransaction(let k, let t, let r) = $0 { return (k, t, r) } else { return nil } }
    }
    private let timeout = BankError.retryable(code: "deadline-exceeded", message: "The request took too long. Send the same request again.")

    private func assertReturnsAtOnce(_ what: String, file: StaticString = #filePath, line: UInt = #line,
                                     _ tap: @escaping @MainActor () async -> Void) async {
        let done = Flag()
        let t = Task { @MainActor in await tap(); done.value = true }
        for _ in 0..<200 where !done.value { await Task.yield() }
        XCTAssertTrue(done.value, "\(what) did not return at once", file: file, line: line)
        _ = t
    }
    private final class Flag: @unchecked Sendable { var value = false }

    // MARK: what may be reversed

    func test_reverse_requiresReason() async {
        let (m, calls) = make()
        XCTAssertFalse(m.canSend)
        m.reason = "   \n "
        XCTAssertFalse(m.canSend)
        XCTAssertEqual(m.sendDisabledReason, "Say why you are reversing this.")
        let r = await m.send()
        XCTAssertEqual(r, [])
        XCTAssertTrue(reversals(calls).isEmpty)
        m.reason = "Entered twice"
        XCTAssertTrue(m.canSend)
        XCTAssertNil(m.sendDisabledReason)
    }

    func test_reasonLimit_is500UTF16UnitsAfterTrimming() {
        let (m, _) = make()
        m.reason = "  " + String(repeating: "a", count: 500) + " "
        XCTAssertTrue(m.canSend)
        m.reason = String(repeating: "a", count: 501)
        XCTAssertFalse(m.canSend)
        XCTAssertEqual(m.validationMessage, "Keep the reason to 500 characters or fewer.")
        m.reason = String(repeating: "😀", count: 251)
        XCTAssertFalse(m.canSend)
        m.reason = String(repeating: "😀", count: 250)
        XCTAssertTrue(m.canSend)
    }

    func test_reversalRow_cannotBeReversed() async {
        let (m, calls) = make(row(type: .reversal, direction: .credit, reverses: "key-1_0"))
        m.reason = "Because"
        XCTAssertFalse(m.canSend)
        XCTAssertEqual(m.unavailableReason, "A reversal cannot be reversed.")
        XCTAssertFalse(ReverseModel.isReversible(row(type: .reversal, direction: .credit)))
        _ = await m.send()
        XCTAssertTrue(reversals(calls).isEmpty)
    }

    func test_alreadyReversedRow_cannotBeReversed() async {
        let (m, calls) = make(row(reversedBy: "key-10_0"))
        m.reason = "Because"
        XCTAssertFalse(m.canSend)
        XCTAssertEqual(m.unavailableReason, "This entry has already been reversed.")
        _ = await m.send()
        XCTAssertTrue(reversals(calls).isEmpty)
        XCTAssertFalse(ReverseModel.isReversible(row(reversedBy: "x")))
        XCTAssertTrue(ReverseModel.isReversible(row()))
    }

    func test_aRowWhoseTypeIsNotUnderstood_butIsRawlyAReversal_cannotBeReversed() {
        let odd = LedgerRow(id: "a_0", userId: "member-1", amount: Cents(value: 1), direction: .credit, type: nil, rawType: "reversal",
                            description: "", timestamp: Date(), businessDate: "2026-11-20", transferId: "a", balanceAfter: nil,
                            requestId: nil, reverses: nil, reversedBy: nil)
        XCTAssertFalse(ReverseModel.isReversible(odd))
    }

    // MARK: sending

    func test_reverse_sendsTransferId_notRowId() async {
        let (m, calls) = make()
        m.reason = "  Entered twice \n"
        calls.enqueue(.reverseTransaction, [String]())
        let r = await m.send()
        XCTAssertEqual(r, [])
        let sent = reversals(calls)
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent.at(0)?.transferId, "key-9")
        XCTAssertNotEqual(sent.at(0)?.transferId, "key-9_0")
        XCTAssertEqual(sent.at(0)?.reason, "Entered twice", "trimmed")
        XCTAssertEqual(m.state, .sent)
    }

    func test_reverse_reportsNegativeAccounts() async {
        let (m, calls) = make()
        m.reason = "Mistake"
        calls.enqueue(.reverseTransaction, ["member-1", "member-2"])
        let r = await m.send()
        XCTAssertEqual(r, ["member-1", "member-2"])
        XCTAssertEqual(m.negativeUids, ["member-1", "member-2"])
        XCTAssertEqual(m.negativeNotes, ["Robin's balance is now below zero.", "Sam's balance is now below zero."])
    }

    func test_negativeAccountNotInTheList_isStillSaid() async {
        let (m, calls) = make()
        m.reason = "Mistake"
        calls.enqueue(.reverseTransaction, ["gone-9"])
        _ = await m.send()
        XCTAssertEqual(m.negativeNotes, ["Another account's balance is now below zero."])
    }

    func test_noNegativeAccounts_noNotes() async {
        let (m, _) = make()
        m.reason = "Mistake"
        _ = await m.send()
        XCTAssertEqual(m.negativeNotes, [])
    }

    func test_serverRefusal_isShownInItsOwnWords_andAnEditUsesANewKey() async {
        let (m, calls) = make()
        m.reason = "Mistake"
        calls.enqueueError(.reverseTransaction, BankError.refused("This entry has already been reversed."))
        _ = await m.send()
        XCTAssertEqual(m.failureMessage, "This entry has already been reversed.")
        XCTAssertFalse(m.needsDismissWarning)
        m.reason = "Mistake, again"
        XCTAssertEqual(m.state, .editing, "an edit clears the old failure")
        _ = await m.send()
        let p = reversals(calls)
        XCTAssertEqual(p.count, 2)
        XCTAssertNotEqual(p.at(0)?.key, p.at(1)?.key)
    }

    func test_secondSendWhileSending_makesNoSecondCall_andLocksTheFields() async {
        let (m, calls) = make()
        m.reason = "Mistake"
        let held = calls.enqueuePending(.reverseTransaction)
        let first = Task { await m.send() }
        await held.enters()
        XCTAssertEqual(m.state, .sending)
        await assertReturnsAtOnce("the second send()") { _ = await m.send() }
        m.reason = "Changed"
        XCTAssertEqual(m.reason, "Mistake", "locked while sending")
        XCTAssertFalse(m.canSend)
        XCTAssertFalse(m.canDismiss)
        XCTAssertEqual(reversals(calls).count, 1)
        held.succeed(["member-1"])
        let r = await first.value
        XCTAssertEqual(r, ["member-1"])
        XCTAssertEqual(reversals(calls).count, 1)
        XCTAssertEqual(m.state, .sent)
        XCTAssertTrue(m.canDismiss)
    }

    func test_sendAfterSent_makesNoSecondCall() async {
        let (m, calls) = make()
        m.reason = "Mistake"
        _ = await m.send()
        let again = await m.send()
        XCTAssertEqual(again, [])
        XCTAssertEqual(reversals(calls).count, 1)
        XCTAssertFalse(m.canSend)
    }

    func test_timeoutThenRetry_reusesTheKey_andNothingIsResentByItself() async {
        let (m, calls) = make()
        m.reason = "Mistake"
        calls.enqueueError(.reverseTransaction, timeout)
        _ = await m.send()
        XCTAssertEqual(reversals(calls).count, 1)
        XCTAssertTrue(m.mayHaveBeenSent)
        XCTAssertTrue(m.canSend, "Try again is offered")
        XCTAssertEqual(m.failureHint, "Try again will not reverse it twice.")
        XCTAssertTrue(m.needsDismissWarning)
        _ = await m.send()
        let p = reversals(calls)
        XCTAssertEqual(p.count, 2)
        XCTAssertEqual(p.at(0)?.key, p.at(1)?.key)
        XCTAssertEqual(m.state, .sent)
        XCTAssertFalse(m.mayHaveBeenSent)
        XCTAssertFalse(m.needsDismissWarning)
        XCTAssertNil(m.earlierAttemptNote)
    }

    func test_offlineThenRetry_reusesTheKey() async {
        let (m, calls) = make()
        m.reason = "Mistake"
        calls.enqueueError(.reverseTransaction, BankError.offline)
        _ = await m.send()
        _ = await m.send()
        XCTAssertEqual(Set(reversals(calls).map(\.key)).count, 1)
    }

    func test_editAfterAnUnknownOutcome_usesANewKey_andKeepsAStandingNote() async {
        let (m, calls) = make()
        m.reason = "Mistake"
        calls.enqueueError(.reverseTransaction, timeout)
        _ = await m.send()
        m.reason = "Mistake, typed better"
        XCTAssertFalse(m.mayHaveBeenSent)
        XCTAssertEqual(m.earlierAttemptNote,
                       "An earlier attempt may also have gone through. If this is refused as already reversed, the entry was reversed.")
        XCTAssertTrue(m.needsDismissWarning)
        _ = await m.send()
        let p = reversals(calls)
        XCTAssertNotEqual(p.at(0)?.key, p.at(1)?.key)
        XCTAssertNotNil(m.earlierAttemptNote, "stays on the result")
        XCTAssertFalse(m.needsDismissWarning)
    }

    func test_dismissWarning_text() {
        XCTAssertEqual(ReverseModel.dismissWarningText,
                       "This reversal may or may not have gone through. If it did, the entry shows as reversed in the history. Check the history before trying again.")
    }

    // MARK: what the sheet says

    func test_summary_saysWhatWillBeReversed() {
        let (m, _) = make()
        XCTAssertEqual(m.summaryTitle, "Withdrawal (-$15.00)")
        XCTAssertEqual(m.accountName, "Robin")
        XCTAssertEqual(m.dateText, "Nov 20, 2026")
        XCTAssertEqual(m.summaryLines, ["Account: Robin", "Dated: Nov 20, 2026"])
        let (c, _) = make(row(type: .deposit, uid: "member-2", cents: 2_500, direction: .credit))
        XCTAssertEqual(c.summaryTitle, "Deposit (+$25.00)")
        XCTAssertEqual(c.accountName, "Sam")
    }

    private let houseSideNote = "This is the house side of a customer's withdrawal. Reversing it also returns the money to that customer's account, and they will be notified."

    func test_scope_oneLeg_saysNothingAboutAnotherAccount() {
        let (d, _) = make(row(type: .deposit, direction: .credit))
        XCTAssertEqual(d.scopeNotes, [])
        let (h, _) = make(row(uid: "manager-1"))
        XCTAssertEqual(h.scopeNotes, [], "the house's own withdrawal has one side")
        let (own, _) = make(row(type: .deposit, uid: "manager-1", direction: .credit))   // a plain deposit into the house
        XCTAssertEqual(own.scopeNotes, [])
        XCTAssertEqual(own.ownerNotice, "Pat will be notified and will see this reason in their transaction history.")
    }

    func test_scope_twoLeg_fromTheMemberSide_namesTheHouseAccount() {
        let (m, _) = make()
        XCTAssertEqual(m.scopeNotes, ["This also reverses the matching deposit in the house account (Pat)."])
        XCTAssertEqual(m.ownerNotice, "Robin will be notified and will see this reason in their transaction history.")
        XCTAssertTrue(m.successSentence.hasSuffix("It also reversed the matching deposit in the house account."), m.successSentence)
    }

    func test_scope_twoLeg_fromTheHouseSide_saysAnotherAccountChangesAndItsOwnerIsTold() {
        let houseLeg = row(type: .deposit, uid: "manager-1", direction: .credit, id: "key-9_1")
        let (m, _) = make(houseLeg)
        XCTAssertEqual(m.scopeNotes, [houseSideNote])
        XCTAssertEqual(m.ownerNotice, "The customer who made the withdrawal will be notified and will see this reason in their transaction history.")
        XCTAssertEqual(m.summaryLines, ["Account: Pat (house account)", "Dated: Nov 20, 2026"])
        XCTAssertTrue(m.successSentence.hasSuffix("It also reversed the matching withdrawal on a customer's account."), m.successSentence)
    }

    func test_scope_twoLeg_houseSide_isAlsoRecognisedByARequestIdOrAMigratedTransferId() {
        let viaRequest = row(type: .deposit, uid: "manager-1", direction: .credit, id: "t_0", transferId: "t", requestId: "req-1")
        XCTAssertEqual(make(viaRequest).0.scopeNotes, [houseSideNote])
        let migrated = row(type: .deposit, uid: "manager-1", direction: .credit, id: "dep-7", transferId: "migrated_wd-3")
        XCTAssertEqual(make(migrated).0.scopeNotes, [houseSideNote], "a migrated house deposit carries the withdrawal's transfer id")
        let migratedOwn = row(type: .deposit, uid: "manager-1", direction: .credit, id: "dep-8", transferId: "migrated_dep-8")
        XCTAssertEqual(make(migratedOwn).0.scopeNotes, [], "its own transfer id: one leg")
    }

    func test_scope_whenTheHouseIsNotKnown() {
        let (m, _) = make(row(), houseUid: nil)
        XCTAssertEqual(m.scopeNotes, ["If a house-account deposit was posted together with this withdrawal, it is reversed too."])
        let (l, _) = make(row(type: .deposit, uid: "manager-1", direction: .credit, id: "key-9_1"), houseUid: nil)
        XCTAssertEqual(l.scopeNotes, [houseSideNote], "an _1 row id is always the house leg")
        XCTAssertEqual(make(row(type: .deposit, direction: .credit), houseUid: nil).0.scopeNotes, [])
    }

    func test_scope_migratedMemberWithdrawal_isHedgedNeverStatedAsFact() async {
        // Migration shares a transfer only when the old data linked a deposit; most migrated withdrawals are one leg.
        let w = row(id: "wd-3", transferId: "migrated_wd-3")
        let (m, calls) = make(w)
        XCTAssertEqual(m.scopeNotes, ["If a house-account deposit was posted together with this withdrawal, it is reversed too."])
        m.reason = "Mistake"
        _ = await m.send()
        XCTAssertFalse(m.successSentence.contains("also reversed"), m.successSentence)
        XCTAssertEqual(calls.calls.count, 1)
    }

    func test_scope_nativeMemberWithdrawal_staysDefinite() {
        XCTAssertEqual(make(row()).0.scopeNotes, ["This also reverses the matching deposit in the house account (Pat)."])
    }

    func test_ownerNotice() {
        let (m, _) = make()
        XCTAssertEqual(m.ownerNotice, "Robin will be notified and will see this reason in their transaction history.")
    }

    func test_signInRefusalOnTryAgain_doesNotSettleAnUnknownAttempt() async {
        let (m, calls) = make()
        m.reason = "Mistake"
        calls.enqueueError(.reverseTransaction, timeout)
        _ = await m.send()
        calls.enqueueError(.reverseTransaction, BankError.managersOnly)
        _ = await m.send()
        XCTAssertTrue(m.mayHaveBeenSent)
        XCTAssertTrue(m.needsDismissWarning)
        _ = await m.send()
        let p = reversals(calls)
        XCTAssertEqual(p.count, 3)
        XCTAssertEqual(Set(p.map(\.key)).count, 1)
        XCTAssertEqual(m.state, .sent)
    }

    func test_signInRefusalOnAFirstSend_isDefinite() async {
        let (m, calls) = make()
        m.reason = "Mistake"
        calls.enqueueError(.reverseTransaction, BankError.notSignedIn)
        _ = await m.send()
        XCTAssertFalse(m.mayHaveBeenSent)
        XCTAssertFalse(m.needsDismissWarning)
    }

    func test_mayHaveChangedTheLedger_afterSuccessOrAnUnknownOutcome_only() async {
        let (m, calls) = make()
        XCTAssertFalse(m.mayHaveChangedTheLedger)
        m.reason = "Mistake"
        calls.enqueueError(.reverseTransaction, BankError.refused("No."))
        _ = await m.send()
        XCTAssertFalse(m.mayHaveChangedTheLedger, "a definite refusal changed nothing")
        calls.enqueueError(.reverseTransaction, timeout)
        _ = await m.send()
        XCTAssertTrue(m.mayHaveChangedTheLedger, "unknown: the history must be reloaded")
        m.reason = "Other"
        XCTAssertTrue(m.mayHaveChangedTheLedger, "still, after an edit abandoned it")
        let (ok, _) = make()
        ok.reason = "Fine"
        _ = await ok.send()
        XCTAssertTrue(ok.mayHaveChangedTheLedger)
    }

    func test_unknownAccountName() {
        let calls = FakeBankCalling()
        let m = ReverseModel(row: row(), calls: calls)
        XCTAssertEqual(m.accountName, "This account")
        XCTAssertEqual(m.ownerNotice, "The account owner will be notified and will see this reason in their transaction history.")
    }

    func test_afterSuccess_resultSentence() async {
        let (m, _) = make()
        m.reason = "Mistake"
        _ = await m.send()
        XCTAssertEqual(m.successSentence, "Reversed the withdrawal of $15.00 on Robin's account. It also reversed the matching deposit in the house account.")
    }
}
