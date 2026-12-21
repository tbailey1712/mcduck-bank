import XCTest
@testable import BankCore

@MainActor
final class RequestWithdrawalModelTests: XCTestCase {
    private let us = Locale(identifier: "en_US")
    private func make(available: Int = 98_000) -> (RequestWithdrawalModel, FakeBankCalling) {
        let calls = FakeBankCalling()
        return (RequestWithdrawalModel(available: Cents(value: available), calls: calls, locale: us), calls)
    }
    private func fill(_ m: RequestWithdrawalModel, _ amount: String = "20.00", _ text: String = "Birthday gift") {
        m.amountText = amount
        m.description = text
    }
    private func createCalls(_ c: FakeBankCalling) -> [(key: OperationKey, amount: Cents, description: String)] {
        c.calls.compactMap { if case .createWithdrawalRequest(let k, let a, let d) = $0 { return (k, a, d) } else { return nil } }
    }
    private let timeout = BankError.retryable(code: "deadline-exceeded", message: "The request took too long. Send the same request again.")

    // MARK: Return key

    func test_returnKey_sendsOnlyAFreshValidAttempt() async {
        let (m, calls) = make()
        XCTAssertFalse(m.returnKeySends, "nothing typed")
        fill(m)
        XCTAssertTrue(m.returnKeySends)
        calls.enqueueError(.createWithdrawalRequest, timeout)
        await m.send()
        XCTAssertFalse(m.returnKeySends, "after a failure Return does not send again (no automatic resend)")
        XCTAssertTrue(m.canSend, "the button itself still can, by a deliberate press")
        m.amountText = "21.00"
        XCTAssertTrue(m.returnKeySends, "editing the amount makes a new attempt")
    }

    func test_returnKey_notWhileSending_orWhenSent() async {
        let (m, calls) = make()
        fill(m)
        let pending = calls.enqueuePending(.createWithdrawalRequest)
        let sending = Task { await m.send() }
        await Task.yield()
        while m.state != .sending { await Task.yield() }
        XCTAssertFalse(m.returnKeySends)
        pending.succeed("req-1")
        await sending.value
        XCTAssertEqual(m.state, .sent)
        XCTAssertFalse(m.returnKeySends, "a held Return must not press anything on the sent screen")
    }

    // MARK: validation

    func test_aboveAvailable_blocksSend() async {
        let (m, calls) = make(available: 98_000)
        fill(m, "980.01")
        XCTAssertEqual(m.validation, .aboveAvailable)
        XCTAssertFalse(m.canSend)
        XCTAssertEqual(m.validationMessage, "That's more than your $980.00 available balance.")
        await m.send()
        XCTAssertTrue(calls.calls.isEmpty)
        XCTAssertEqual(m.state, .editing)
    }

    func test_exactlyAvailable_isAllowed() {
        let (m, _) = make(available: 98_000)
        fill(m, "980.00")
        XCTAssertEqual(m.validation, .ok)
        XCTAssertTrue(m.canSend)
    }

    func test_amountValidation_emptyBadAndRefusedAmounts() {
        let (m, _) = make()
        fill(m, "", "x")
        XCTAssertEqual(m.validation, .empty)
        XCTAssertNil(m.validationMessage, "nothing typed yet, so no complaint")
        for (text, err) in [("abc", AmountParseError.notANumber), ("0", .notPositive), ("0.00", .notPositive), ("-5", .notPositive),
                            ("1.234", .tooManyDecimals), ("1000000.01", .tooLarge)] {
            m.amountText = text
            XCTAssertEqual(m.validation, .badAmount(err), text)
            XCTAssertFalse(m.canSend, text)
            XCTAssertNotNil(m.validationMessage, text)
        }
    }

    func test_amountAboveContractMaximum_isBlockedEvenIfAvailable() {
        let (m, _) = make(available: 200_000_000)
        fill(m, "1000000.01")
        XCTAssertEqual(m.validation, .badAmount(.tooLarge))
        m.amountText = "1000000.00"
        XCTAssertEqual(m.validation, .ok)
    }

    func test_amountParsedWithTheLocale() {
        let calls = FakeBankCalling()
        let m = RequestWithdrawalModel(available: Cents(value: 98_000), calls: calls, locale: Locale(identifier: "de_DE"))
        fill(m, "20,50")
        XCTAssertEqual(m.validation, .ok)
        XCTAssertEqual(m.parsedAmount, Cents(value: 2_050))
    }

    func test_descriptionRequired() async {
        let (m, calls) = make()
        fill(m, "20.00", "")
        XCTAssertEqual(m.validation, .descriptionMissing)
        m.description = "   \n "
        XCTAssertEqual(m.validation, .descriptionMissing)
        XCTAssertFalse(m.canSend)
        await m.send()
        XCTAssertTrue(calls.calls.isEmpty)
    }

    func test_description501Characters_blocked() {
        let (m, _) = make()
        fill(m, "20.00", String(repeating: "a", count: 500))
        XCTAssertEqual(m.validation, .ok)
        m.description = String(repeating: "a", count: 501)
        XCTAssertEqual(m.validation, .descriptionTooLong)
        XCTAssertFalse(m.canSend)
    }

    func test_descriptionLength_countsUTF16UnitsLikeTheServer() {
        let (m, _) = make()
        // One emoji is one Character but two UTF-16 units; the server counts units, so 250 emoji = 500 is the most.
        fill(m, "20.00", String(repeating: "😀", count: 250))
        XCTAssertEqual(m.validation, .ok)
        m.description = String(repeating: "😀", count: 250) + "a"
        XCTAssertEqual(m.validation, .descriptionTooLong)
    }

    func test_descriptionLength_isCountedAfterTrimming() {
        let (m, _) = make()
        fill(m, "20.00", "  " + String(repeating: "a", count: 500) + "  ")
        XCTAssertEqual(m.validation, .ok)
    }

    // MARK: sending

    func test_send_passesCentsAndTrimmedDescription() async {
        let (m, calls) = make()
        fill(m, "$20.5", "  Birthday gift \n")
        await m.send()
        let sent = createCalls(calls)
        XCTAssertEqual(sent.count, 1)
        XCTAssertEqual(sent[0].amount, Cents(value: 2_050))
        XCTAssertEqual(sent[0].description, "Birthday gift")
        XCTAssertEqual(m.state, .sent)
    }

    func test_doubleSend_makesOneCall() async {
        let (m, calls) = make()
        fill(m)
        let held = calls.enqueuePending(.createWithdrawalRequest)
        let first = Task { await m.send() }
        await held.waitUntilEntered()
        XCTAssertEqual(m.state, .sending)
        var secondReturned = false
        let second = Task { await m.send(); secondReturned = true }   // must come back at once, not wait for the first
        for _ in 0..<50 { await Task.yield() }
        XCTAssertTrue(secondReturned, "the second send() is ignored, not queued behind the first")
        XCTAssertEqual(createCalls(calls).count, 1)
        XCTAssertEqual(m.state, .sending)
        held.succeed("req-1")
        await first.value
        await second.value
        XCTAssertEqual(createCalls(calls).count, 1)
        XCTAssertEqual(m.state, .sent)
    }

    func test_sendAfterSent_makesNoSecondRequest() async {
        let (m, calls) = make()
        fill(m)
        await m.send()
        await m.send()
        XCTAssertEqual(createCalls(calls).count, 1)
    }

    func test_whileSending_fieldsButtonAndDismissAreLocked() async {
        let (m, calls) = make()
        fill(m)
        XCTAssertTrue(m.fieldsEnabled)
        XCTAssertTrue(m.canDismiss)
        let held = calls.enqueuePending(.createWithdrawalRequest)
        let t = Task { await m.send() }
        await held.waitUntilEntered()
        XCTAssertFalse(m.fieldsEnabled)
        XCTAssertFalse(m.canSend)
        XCTAssertFalse(m.canDismiss)
        held.succeed("req-1")
        await t.value
        XCTAssertFalse(m.fieldsEnabled, "after a send the form is done")
        XCTAssertTrue(m.canDismiss)
    }

    func test_whileSending_editsAreIgnored() async {
        let (m, calls) = make()
        fill(m)
        let held = calls.enqueuePending(.createWithdrawalRequest)
        let t = Task { await m.send() }
        await held.waitUntilEntered()
        m.amountText = "5.00"
        m.description = "other"
        XCTAssertEqual(m.amountText, "20.00")
        XCTAssertEqual(m.description, "Birthday gift")
        held.succeed("req-1")
        await t.value
    }

    func test_timeoutThenRetry_reusesKey() async {
        let (m, calls) = make()
        fill(m)
        calls.enqueueError(.createWithdrawalRequest, timeout)
        await m.send()
        XCTAssertEqual(m.state, .failed(timeout))
        XCTAssertTrue(m.canSend, "a retry is offered")
        await m.send()
        let sent = createCalls(calls)
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent[0].key, sent[1].key)
        XCTAssertEqual(m.state, .sent)
    }

    func test_offlineThenRetry_reusesKey() async {
        let (m, calls) = make()
        fill(m)
        calls.enqueueError(.createWithdrawalRequest, BankError.offline)
        await m.send()
        await m.send()
        let sent = createCalls(calls)
        XCTAssertEqual(sent.count, 2)
        XCTAssertEqual(sent[0].key, sent[1].key)
    }

    func test_serverRefusal_showsMessage_andAllowsEditing() async {
        let (m, calls) = make()
        fill(m)
        calls.enqueueError(.createWithdrawalRequest, BankError.refused("Not enough available balance."))
        await m.send()
        XCTAssertEqual(m.state, .failed(.refused("Not enough available balance.")))
        XCTAssertEqual(m.failureMessage, "Not enough available balance.")
        XCTAssertTrue(m.fieldsEnabled)
        m.amountText = "10.00"
        XCTAssertEqual(m.state, .editing)
        XCTAssertNil(m.failureMessage)
        await m.send()
        XCTAssertEqual(createCalls(calls)[1].amount, Cents(value: 1_000))
        XCTAssertEqual(m.state, .sent)
    }

    func test_resendAfterRefusal_unchangedInput_usesNewKey() async {
        // Contract 2.1: only successes are remembered, so a refused key is not recorded; a new key is equally safe and
        // can never meet a stored request.
        let (m, calls) = make()
        fill(m)
        calls.enqueueError(.createWithdrawalRequest, BankError.refused("Not enough available balance."))
        await m.send()
        await m.send()
        let sent = createCalls(calls)
        XCTAssertEqual(sent.count, 2)
        XCTAssertNotEqual(sent[0].key, sent[1].key)
    }

    func test_editingAfterFailure_usesNewKey() async {
        let (m, calls) = make()
        fill(m)
        calls.enqueueError(.createWithdrawalRequest, timeout)
        await m.send()
        m.amountText = "21.00"
        await m.send()
        let sent = createCalls(calls)
        XCTAssertEqual(sent.count, 2)
        XCTAssertNotEqual(sent[0].key, sent[1].key)
        XCTAssertEqual(sent[1].amount, Cents(value: 2_100))
    }

    func test_editingDescriptionAfterFailure_usesNewKey() async {
        let (m, calls) = make()
        fill(m)
        calls.enqueueError(.createWithdrawalRequest, timeout)
        await m.send()
        m.description = "Birthday present"
        await m.send()
        let sent = createCalls(calls)
        XCTAssertEqual(sent.count, 2)
        XCTAssertNotEqual(sent[0].key, sent[1].key)
        XCTAssertEqual(sent[1].description, "Birthday present")
    }

    func test_retryAfterRetryableFailureOfASecondKey_reusesThatSecondKey() async {
        let (m, calls) = make()
        fill(m)
        calls.enqueueError(.createWithdrawalRequest, timeout)
        await m.send()
        m.amountText = "21.00"
        calls.enqueueError(.createWithdrawalRequest, timeout)
        await m.send()
        await m.send()
        let sent = createCalls(calls)
        XCTAssertEqual(sent.count, 3)
        XCTAssertNotEqual(sent[0].key, sent[1].key)
        XCTAssertEqual(sent[1].key, sent[2].key)
    }

    // MARK: dismissing

    func test_dismissWarning_afterRetryableFailure() async {
        let (m, calls) = make()
        fill(m)
        XCTAssertFalse(m.needsDismissWarning)
        calls.enqueueError(.createWithdrawalRequest, timeout)
        await m.send()
        XCTAssertTrue(m.needsDismissWarning)
        XCTAssertTrue(m.canDismiss, "allowed, after the warning")
        XCTAssertEqual(RequestWithdrawalModel.dismissWarningText,
                       "Your request may or may not have been sent. If it was, it will show in Pending on Home. Check Pending before asking again.")
        m.amountText = "21.00"
        XCTAssertTrue(m.needsDismissWarning, "an edit does not make the earlier attempt known")
        await m.send()
        XCTAssertFalse(m.needsDismissWarning, "sent: Done closes without an alert (the note stays on screen)")
        XCTAssertNotNil(m.earlierAttemptNote)
    }

    // MARK: no automatic resend

    func test_retryableFailure_isOneAttempt_noAutomaticResend() async {
        let (m, calls) = make()
        fill(m)
        calls.enqueueError(.createWithdrawalRequest, timeout)
        calls.enqueueError(.createWithdrawalRequest, timeout)
        await m.send()
        XCTAssertEqual(createCalls(calls).count, 1, "one send() is one attempt; Try again is the person's tap")
        XCTAssertEqual(m.state, .failed(timeout))
    }

    func test_failureHint_saysTryAgainIsSafe_onlyWhenTheKeyIsKept() async {
        let (m, calls) = make()
        fill(m)
        XCTAssertNil(m.failureHint)
        calls.enqueueError(.createWithdrawalRequest, timeout)
        await m.send()
        XCTAssertEqual(m.failureHint, "Try again will not create a second request.")
        calls.enqueueError(.createWithdrawalRequest, BankError.refused("Not enough available balance."))
        await m.send()
        XCTAssertNil(m.failureHint, "a refusal is a fresh start, not a retry")
    }

    // MARK: a possibly-sent earlier request stays visible

    func test_timeoutEditSend_keepsNoteWithTheEarlierAmount() async {
        let (m, calls) = make()
        fill(m)
        calls.enqueueError(.createWithdrawalRequest, timeout)
        await m.send()
        XCTAssertNil(m.earlierAttemptNote, "the same attempt can still be retried: the dismiss warning covers it")
        m.amountText = "21.00"
        XCTAssertEqual(m.earlierAttemptNote, "An earlier request for $20.00 may also have been sent. Check Pending on Home.")
        await m.send()
        XCTAssertEqual(m.state, .sent)
        XCTAssertEqual(m.earlierAttemptNote, "An earlier request for $20.00 may also have been sent. Check Pending on Home.")
    }

    func test_timeoutRetrySameKeySuccess_noNote() async {
        let (m, calls) = make()
        fill(m)
        calls.enqueueError(.createWithdrawalRequest, timeout)
        await m.send()
        await m.send()
        XCTAssertEqual(m.state, .sent)
        XCTAssertNil(m.earlierAttemptNote)
        XCTAssertFalse(m.mayHaveBeenSent, "the same operation answered")
    }

    func test_timeoutRetrySameKeyRefused_noNote_noWarning() async {
        let (m, calls) = make()
        fill(m)
        calls.enqueueError(.createWithdrawalRequest, timeout)
        await m.send()
        calls.enqueueError(.createWithdrawalRequest, BankError.refused("Not enough available balance."))
        await m.send()
        XCTAssertNil(m.earlierAttemptNote)
        XCTAssertFalse(m.mayHaveBeenSent, "a refusal of the same key proves nothing was created")
        XCTAssertFalse(m.needsDismissWarning)
    }

    func test_twoAbandonedAttempts_noteListsBothAmounts() async {
        let (m, calls) = make()
        fill(m)
        calls.enqueueError(.createWithdrawalRequest, timeout)
        await m.send()
        m.amountText = "21.00"
        calls.enqueueError(.createWithdrawalRequest, timeout)
        await m.send()
        m.amountText = "22.00"
        XCTAssertEqual(m.earlierAttemptNote,
                       "Earlier requests for $20.00 and $21.00 may also have been sent. Check Pending on Home.")
        await m.send()
        XCTAssertEqual(m.state, .sent)
        XCTAssertEqual(m.earlierAttemptNote,
                       "Earlier requests for $20.00 and $21.00 may also have been sent. Check Pending on Home.")
    }

    func test_refusalOfANewKey_doesNotForgetAnAbandonedAttempt() async {
        let (m, calls) = make()
        fill(m)
        calls.enqueueError(.createWithdrawalRequest, timeout)
        await m.send()
        m.amountText = "21.00"
        calls.enqueueError(.createWithdrawalRequest, BankError.refused("Not enough available balance."))
        await m.send()
        XCTAssertNotNil(m.earlierAttemptNote)
        XCTAssertTrue(m.needsDismissWarning)
    }

    func test_sentRequestId_isTheReturnedId() async {
        let (m, calls) = make()
        fill(m)
        XCTAssertNil(m.sentRequestId)
        calls.enqueue(.createWithdrawalRequest, "req-9")
        await m.send()
        XCTAssertEqual(m.sentRequestId, "req-9")
    }

    func test_noDismissWarning_afterRefusalOrBeforeSending() async {
        let (m, calls) = make()
        fill(m)
        calls.enqueueError(.createWithdrawalRequest, BankError.refused("Not enough available balance."))
        await m.send()
        XCTAssertFalse(m.needsDismissWarning, "a refusal is definite: nothing was created")
    }

    // MARK: disabled reason

    func test_sendDisabledReason() {
        let (m, _) = make()
        XCTAssertEqual(m.sendDisabledReason, "Enter an amount.")
        m.amountText = "20"
        XCTAssertEqual(m.sendDisabledReason, "Say what it's for.")
        m.description = "x"
        XCTAssertNil(m.sendDisabledReason)
        m.amountText = "9999"
        XCTAssertEqual(m.sendDisabledReason, "That's more than your $980.00 available balance.")
    }

    func test_signInRefusalOnRetry_doesNotSettleAnUnknownAttempt() async {
        let (m, calls) = make()
        fill(m)
        calls.enqueueError(.createWithdrawalRequest, timeout)
        await m.send()
        calls.enqueueError(.createWithdrawalRequest, BankError.notSignedIn)
        await m.send()
        XCTAssertTrue(m.mayHaveBeenSent, "the sign-in answer says nothing about the first attempt")
        XCTAssertTrue(m.needsDismissWarning)
        await m.send()
        let sent = createCalls(calls)
        XCTAssertEqual(sent.count, 3)
        XCTAssertEqual(Set(sent.map(\.key)).count, 1, "still the first attempt's key")
        XCTAssertEqual(m.state, .sent)
    }

    func test_signInRefusalOnAFirstAttempt_isDefinite() async {
        let (m, calls) = make()
        fill(m)
        calls.enqueueError(.createWithdrawalRequest, BankError.managersOnly)
        await m.send()
        XCTAssertFalse(m.mayHaveBeenSent)
        XCTAssertFalse(m.needsDismissWarning)
    }
}
