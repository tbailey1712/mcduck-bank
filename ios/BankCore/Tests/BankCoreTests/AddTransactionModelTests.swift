import XCTest
@testable import BankCore

@MainActor
final class AddTransactionModelTests: XCTestCase {
    private let us = Locale(identifier: "en_US")
    /// 2026-12-20 12:00 Central (18:00 UTC).
    private let noon = Date(timeIntervalSince1970: 1_797_789_600)

    private func account(_ id: String, _ name: String, balance: Int = 100_000, held: Int = 2_000) -> Account {
        Account(id: id, displayName: name, email: "\(id)@example.com", balance: Cents(value: balance), held: Cents(value: held))
    }
    private var robin: Account { account("member-1", "Robin") }
    private var sam: Account { account("member-2", "Sam", balance: 5_000, held: 0) }
    private var house: Account { account("manager-1", "Pat", balance: 0, held: 0) }

    private func make(uid: String? = "member-1", houseUid: String? = "manager-1", now: Date? = nil)
        -> (AddTransactionModel, FakeBankCalling) {
        let calls = FakeBankCalling()
        let when = now ?? noon
        let m = AddTransactionModel(accounts: [robin, sam, house], uid: uid, houseUid: houseUid, calls: calls, now: { when },
                                    monotonic: alwaysLater(), locale: us)
        return (m, calls)
    }
    /// The bank's clock stands still; the one that times the review page moves only when told.
    private func makeTimed() -> (AddTransactionModel, FakeBankCalling, FakeTime) {
        let calls = FakeBankCalling(), time = FakeTime(), when = noon
        let m = AddTransactionModel(accounts: [robin, sam, house], uid: "member-1", houseUid: "manager-1", calls: calls,
                                    now: { when }, monotonic: { time.now }, locale: us)
        return (m, calls, time)
    }
    private final class FakeTime {
        private(set) var now = ContinuousClock.now
        func pass(_ d: Duration) { now += d }
    }
    private func fill(_ m: AddTransactionModel, _ amount: String = "25.00", _ text: String = "Weekly allowance") {
        m.amountText = amount
        m.description = text
    }
    /// Form to confirmation.
    private func review(_ m: AddTransactionModel, _ amount: String = "25.00", _ text: String = "Weekly allowance") {
        fill(m, amount, text)
        m.review()
    }
    private func posts(_ c: FakeBankCalling) -> [(key: OperationKey, uid: String, type: EntryType, amount: Cents, description: String?, date: String?)] {
        c.calls.compactMap {
            if case .adminCreateTransaction(let k, let u, let t, let a, let d, let b) = $0 { return (k, u, t, a, d, b) } else { return nil }
        }
    }
    private let timeout = BankError.retryable(code: "deadline-exceeded", message: "The request took too long. Send the same request again.")

    private let unconfirmed = "This entry may have been added. Try again is safe: it will not add it twice."

    /// A tap that must be ignored returns at once; joining a call in flight would wait, which this reports as a failure.
    private func assertReturnsAtOnce(_ what: String, file: StaticString = #filePath, line: UInt = #line,
                                     _ tap: @escaping @MainActor () async -> Void) async {
        let done = Flag()
        let t = Task { @MainActor in await tap(); done.value = true }
        for _ in 0..<200 where !done.value { await Task.yield() }
        XCTAssertTrue(done.value, "\(what) did not return at once", file: file, line: line)
        _ = t
    }
    private final class Flag: @unchecked Sendable { var value = false }

    // MARK: date

    func test_defaultDateIsCentralToday_notDeviceDay() {
        let saved = NSTimeZone.default
        defer { NSTimeZone.default = saved }
        NSTimeZone.default = TimeZone(identifier: "Pacific/Auckland")!      // UTC+13
        // 00:30 on Dec 21 in Auckland is 05:30 on Dec 20 in Chicago.
        let justAfterAucklandMidnight = Date(timeIntervalSince1970: 1_797_766_200)
        let (m, _) = make(now: justAfterAucklandMidnight)
        XCTAssertEqual(m.businessDate, "2026-12-20")
        XCTAssertEqual(m.validation, .empty, "the default date is not what blocks the form")
        fill(m)
        XCTAssertEqual(m.validation, .ok)
    }

    func test_futureDateBlocked() async {
        let (m, calls) = make()
        fill(m)
        m.businessDate = "2026-12-21"
        XCTAssertEqual(m.validation, .badDate)
        XCTAssertFalse(m.canReview)
        XCTAssertEqual(m.validationMessage, "The date can't be in the future.")
        m.review()
        XCTAssertEqual(m.step, .form)
        await m.send()
        XCTAssertTrue(posts(calls).isEmpty)
        m.businessDate = "2026-12-20"
        XCTAssertEqual(m.validation, .ok, "today is allowed")
        m.businessDate = "2026-02-30"
        XCTAssertEqual(m.validation, .badDate, "not a real date")
    }

    func test_pastDates_areAllowed_andSentAsTyped() async {
        let (m, calls) = make()
        fill(m)
        m.businessDate = "2020-02-29"
        XCTAssertEqual(m.validation, .ok)
        m.review()
        await m.send()
        XCTAssertEqual(posts(calls).first?.date, "2020-02-29")
    }

    func test_dateJustBeforeCentralMidnight_isNotFuture() {
        // 2026-12-21 05:59 UTC is 2026-12-20 23:59 Central; Dec 21 is still tomorrow there.
        let (m, _) = make(now: Date(timeIntervalSince1970: 1_797_832_740))
        fill(m)
        m.businessDate = "2026-12-21"
        XCTAssertEqual(m.validation, .badDate)
        m.businessDate = "2026-12-20"
        XCTAssertEqual(m.validation, .ok)
    }

    // MARK: description, amount, account

    func test_blankDescription_sendsNil() async {
        let (m, calls) = make()
        review(m, "25.00", "  \n ")
        await m.send()
        XCTAssertEqual(posts(calls).count, 1)
        XCTAssertNil(posts(calls).at(0)?.description)
    }

    func test_description_isTrimmed() async {
        let (m, calls) = make()
        review(m, "25.00", "  Weekly allowance \n")
        await m.send()
        XCTAssertEqual(posts(calls).at(0)?.description, "Weekly allowance")
    }

    func test_descriptionLimit_countsUTF16UnitsOfTheTrimmedText() {
        let (m, _) = make()
        fill(m, "25.00", "  " + String(repeating: "a", count: 500) + "  ")
        XCTAssertEqual(m.validation, .ok)
        m.description = String(repeating: "a", count: 501)
        XCTAssertEqual(m.validation, .descriptionTooLong)
        XCTAssertEqual(m.validationMessage, "Keep the description to 500 characters or fewer.")
        m.description = String(repeating: "😀", count: 250)
        XCTAssertEqual(m.validation, .ok)
        m.description = String(repeating: "😀", count: 250) + "a"
        XCTAssertEqual(m.validation, .descriptionTooLong)
    }

    func test_amountValidation() {
        let (m, _) = make()
        XCTAssertEqual(m.validation, .empty)
        XCTAssertNil(m.validationMessage, "nothing typed yet, so no complaint")
        for (text, err) in [("abc", AmountParseError.notANumber), ("0", .notPositive), ("-5", .notPositive),
                            ("1.234", .tooManyDecimals), ("1000000.01", .tooLarge)] {
            m.amountText = text
            XCTAssertEqual(m.validation, .badAmount(err), text)
            XCTAssertFalse(m.canReview, text)
            XCTAssertNotNil(m.validationMessage, text)
        }
        m.amountText = "1000000.00"
        XCTAssertEqual(m.validation, .ok, "the contract's maximum is allowed")
    }

    func test_amountParsedWithTheLocale() {
        let calls = FakeBankCalling()
        let m = AddTransactionModel(accounts: [robin], calls: calls, now: { self.noon }, locale: Locale(identifier: "de_DE"))
        m.amountText = "25,50"
        XCTAssertEqual(m.parsedAmount, Cents(value: 2_550))
    }

    func test_noAccountChosen_blocksReview() {
        let (m, _) = make(uid: nil)
        XCTAssertEqual(m.uid, "member-1", "the first account is chosen when none is given")
        let empty = AddTransactionModel(accounts: [], calls: FakeBankCalling(), now: { self.noon }, locale: us)
        empty.amountText = "5"
        XCTAssertEqual(empty.validation, .noAccount)
        let unknown = AddTransactionModel(accounts: [robin], uid: "ghost", calls: FakeBankCalling(), now: { self.noon }, locale: us)
        unknown.amountText = "5"
        XCTAssertEqual(unknown.validation, .noAccount)
    }

    func test_types_areTheFourManualOnes() {
        XCTAssertEqual(AddTransactionModel.types, [.deposit, .withdrawal, .serviceCharge, .interest])
        XCTAssertEqual(AddTransactionModel.title(.serviceCharge), "Service charge")
    }

    // MARK: confirmation

    func test_confirmation_locksTheFields() {
        let (m, _) = make()
        review(m)
        m.businessDate = "2026-11-20"   // ignored
        XCTAssertEqual(m.step, .confirm)
        XCTAssertEqual(m.businessDate, "2026-12-20")
    }

    /// "Add entry" sits where "Review" was: the second click of a double-click must not post what nobody has read.
    func test_confirm_doesNothingUntilTheReviewPageHasBeenUpForAMoment() async {
        let (m, calls, time) = makeTimed()
        review(m)
        await m.confirm()
        time.pass(.milliseconds(590))
        await m.confirm()
        XCTAssertEqual(m.step, .confirm)
        XCTAssertTrue(posts(calls).isEmpty)
        time.pass(.milliseconds(10))
        await m.confirm()
        XCTAssertEqual(m.step, .sent)
        XCTAssertEqual(posts(calls).count, 1)
    }

    func test_confirm_waitsAgain_afterBackAndReview() async {
        let (m, calls, time) = makeTimed()
        review(m)
        time.pass(.seconds(5))
        m.back()
        m.review()
        time.pass(.milliseconds(590))
        await m.confirm()
        XCTAssertEqual(m.step, .confirm)
        XCTAssertTrue(posts(calls).isEmpty)
        time.pass(.milliseconds(10))
        await m.confirm()
        XCTAssertEqual(posts(calls).count, 1)
    }

    func test_twoConfirms_sendOnce() async {
        let (m, calls, time) = makeTimed()
        review(m)
        time.pass(.seconds(1))
        let pending = calls.enqueuePending(.adminCreateTransaction)
        let first = Task { await m.confirm() }
        while m.step != .sending { await Task.yield() }
        await assertReturnsAtOnce("a second confirm") { await m.confirm() }
        pending.succeed(Cents(value: 102_500))
        await first.value
        await m.confirm()
        XCTAssertEqual(m.step, .sent)
        XCTAssertEqual(posts(calls).count, 1)
    }

    func test_confirm_isForTheReviewPageOnly() async {
        let (m, calls, time) = makeTimed()
        fill(m)
        time.pass(.seconds(1))
        await m.confirm()
        XCTAssertEqual(m.step, .form)
        m.review()
        time.pass(.seconds(1))
        calls.enqueueError(.adminCreateTransaction, timeout)
        await m.confirm()
        await m.confirm()
        XCTAssertEqual(m.step, .failed(timeout), "only Try again sends from here")
        XCTAssertEqual(posts(calls).count, 1)
    }

    /// "Add another" and "Edit entry" sit where "Add entry" was: a stray extra click must not hide the result.
    func test_addAnother_doesNothingUntilTheAddedPageHasBeenUpForAMoment() async {
        let (m, calls, time) = makeTimed()
        review(m)
        time.pass(.seconds(5))
        let pending = calls.enqueuePending(.adminCreateTransaction)
        let sending = Task { await m.confirm() }
        await pending.enters()
        time.pass(.seconds(5))                                 // a slow answer: the wait starts when the page appears
        pending.succeed(Cents(value: 102_500))
        await sending.value
        m.addAnother()
        time.pass(.milliseconds(590))
        m.addAnother()
        XCTAssertEqual(m.step, .sent)
        XCTAssertNotNil(m.sentReceipt)
        time.pass(.milliseconds(10))
        m.addAnother()
        XCTAssertEqual(m.step, .form)
    }

    func test_editEntry_doesNothingUntilTheFailedPageHasBeenUpForAMoment() async {
        for error in [timeout, .refused("Account not found.")] {
            let (m, calls, time) = makeTimed()
            review(m)
            time.pass(.seconds(5))
            let pending = calls.enqueuePending(.adminCreateTransaction)
            let sending = Task { await m.confirm() }
            await pending.enters()
            time.pass(.seconds(5))
            pending.fail(error)
            await sending.value
            m.editEntry()
            time.pass(.milliseconds(590))
            m.editEntry()
            XCTAssertEqual(m.step, .failed(error))
            time.pass(.milliseconds(10))
            m.editEntry()
            XCTAssertEqual(m.step, .form)
        }
    }

    func test_tryAgain_needsNoWait_andEditEntryWaitsAgainAfterIt() async {
        let (m, calls, time) = makeTimed()
        review(m)
        time.pass(.seconds(5))
        calls.enqueueError(.adminCreateTransaction, timeout)
        await m.confirm()
        time.pass(.seconds(5))
        calls.enqueueError(.adminCreateTransaction, timeout)
        await m.send()
        m.editEntry()
        XCTAssertEqual(m.step, .failed(timeout), "a new failed page")
        await m.send()
        XCTAssertEqual(m.step, .sent)
        XCTAssertEqual(posts(calls).count, 3)
        XCTAssertEqual(Set(posts(calls).map(\.key)).count, 1)
    }

    func test_withdrawalConfirmation_saysTheHouseAccountGainsToo_exceptForTheHouseItself() {
        let (m, _) = make()
        m.type = .withdrawal
        review(m, "15.00")
        XCTAssertEqual(m.confirmationNotes, ["The same amount is added to the house account."])
        let (h, _) = make(uid: "manager-1")
        h.type = .withdrawal
        review(h, "15.00")
        XCTAssertEqual(h.confirmationNotes, [])
        let (d, _) = make()
        review(d)
        XCTAssertEqual(d.confirmationNotes, [], "a deposit touches one account")
        let (s, _) = make()
        s.type = .serviceCharge
        review(s, "2.00")
        XCTAssertEqual(s.confirmationNotes, [], "a service charge is single-sided: nothing goes to the house")
    }

    func test_back_returnsToTheForm_keepingWhatWasTyped() {
        let (m, _) = make()
        review(m)
        m.back()
        XCTAssertEqual(m.step, .form)
        XCTAssertEqual(m.amountText, "25.00")
        XCTAssertEqual(m.description, "Weekly allowance")
    }

    // MARK: advisory

    func test_debitAboveAvailable_isLeftToServer_andMessageShown() async {
        let (m, calls) = make()
        m.type = .withdrawal
        fill(m, "980.01")
        XCTAssertEqual(m.validation, .ok, "the form does not block it")
        XCTAssertTrue(m.canReview)
        XCTAssertEqual(m.advisory, "That is more than Robin's available balance of $980.00. The bank may refuse it.")
        m.review()
        XCTAssertEqual(m.advisory, "That is more than Robin's available balance of $980.00. The bank may refuse it.", "also shown on the confirmation")
        calls.enqueueError(.adminCreateTransaction, BankError.refused("Not enough available balance."))
        await m.send()
        XCTAssertEqual(posts(calls).count, 1, "the server decides")
        XCTAssertEqual(m.step, .failed(.refused("Not enough available balance.")))
        XCTAssertEqual(m.failureMessage, "Not enough available balance.")
    }

    func test_advisory_onlyForDebitsAboveAvailable() {
        let (m, _) = make()
        fill(m, "980.00")
        m.type = .withdrawal
        XCTAssertNil(m.advisory, "exactly available")
        m.type = .serviceCharge
        m.amountText = "980.01"
        XCTAssertNotNil(m.advisory)
        m.type = .deposit
        XCTAssertNil(m.advisory)
        m.type = .interest
        XCTAssertNil(m.advisory)
        m.type = .withdrawal
        m.uid = "member-2"
        XCTAssertEqual(m.advisory, "That is more than Sam's available balance of $50.00. The bank may refuse it.")
    }

    // MARK: the balances are as they were when the sheet opened

    private func accountLabels(_ m: AddTransactionModel) -> [String] { m.accounts.map(m.accountLabel) }
    private let labelsWithBalances = ["Robin ($1,000.00)", "Sam ($50.00)", "Pat ($0.00)"]

    func test_accountLabel_usesTheEmailWithoutAName() {
        let m = AddTransactionModel(accounts: [account("member-3", "")], calls: FakeBankCalling(), now: { self.noon }, locale: us)
        XCTAssertEqual(accountLabels(m), ["member-3@example.com ($1,000.00)"])
    }

    func test_balancesAndNotice_goOnceTheSheetHasSentAnEntry() async {
        let (m, _) = make()
        m.type = .withdrawal
        XCTAssertEqual(accountLabels(m), labelsWithBalances, "before")
        review(m, "980.01")
        XCTAssertNotNil(m.advisory, "before")
        await m.send()
        XCTAssertEqual(m.step, .sent)
        m.addAnother()
        XCTAssertEqual(accountLabels(m), ["Robin", "Sam", "Pat"])
        fill(m, "980.01")
        XCTAssertNil(m.advisory, "the form")
        m.uid = "member-2"
        XCTAssertNil(m.advisory, "any account: a withdrawal moves the house account too")
        m.review()
        XCTAssertEqual(m.step, .confirm)
        XCTAssertNil(m.advisory, "the review page")
    }

    func test_balancesAndNotice_goWhileAnAttemptMayHaveGoneThrough() async {
        let (m, calls) = make()
        m.type = .withdrawal
        review(m, "980.01")
        XCTAssertNotNil(m.advisory, "before")
        calls.enqueueError(.adminCreateTransaction, timeout)
        await m.send()
        m.editEntry()
        XCTAssertEqual(accountLabels(m), ["Robin", "Sam", "Pat"])
        XCTAssertNil(m.advisory, "the same entry on the form")
        m.review()
        XCTAssertNil(m.advisory, "and on the review page")
        m.back()
        m.amountText = "990.00"
        XCTAssertEqual(accountLabels(m), ["Robin", "Sam", "Pat"], "an edit settles nothing")
        XCTAssertNil(m.advisory)
        m.review()
        XCTAssertNil(m.advisory)
    }

    func test_balancesAndNotice_stayAfterADefiniteRefusal() async {
        let (m, calls) = make()
        m.type = .withdrawal
        review(m, "980.01")
        calls.enqueueError(.adminCreateTransaction, BankError.refused("Not enough available balance."))
        await m.send()
        m.editEntry()
        XCTAssertEqual(accountLabels(m), labelsWithBalances, "nothing was posted")
        XCTAssertNotNil(m.advisory)
    }

    // MARK: sending

    func test_send_postsOnce_withTheFieldsAndAnExplicitDate() async {
        let (m, calls) = make(uid: "member-2")
        m.type = .withdrawal
        review(m, "$15.5", "Books")
        calls.enqueue(.adminCreateTransaction, Cents(value: 3_450))
        await m.send()
        let p = posts(calls)
        XCTAssertEqual(p.count, 1)
        XCTAssertEqual(p.at(0)?.uid, "member-2")
        XCTAssertEqual(p.at(0)?.type, .withdrawal)
        XCTAssertEqual(p.at(0)?.amount, Cents(value: 1_550))
        XCTAssertEqual(p.at(0)?.description, "Books")
        XCTAssertEqual(p.at(0)?.date, "2026-12-20")
        XCTAssertEqual(m.step, .sent)
        XCTAssertEqual(m.sentBalanceAfter, Cents(value: 3_450))
        XCTAssertEqual(m.successSentence, "Withdrew $15.50 from Sam's account.")
    }

    func test_successSentences() async {
        for (type, text) in [(EntryType.deposit, "Deposited $25.00 into Robin's account."),
                             (.serviceCharge, "Charged a $25.00 service fee to Robin's account."),
                             (.interest, "Paid $25.00 interest into Robin's account.")] {
            let (m, _) = make()
            m.type = type
            review(m)
            await m.send()
            XCTAssertEqual(m.successSentence, text)
        }
    }

    func test_sendFromTheForm_doesNothing() async {
        let (m, calls) = make()
        fill(m)
        await m.send()
        XCTAssertTrue(posts(calls).isEmpty, "only the confirmation sends")
        XCTAssertEqual(m.step, .form)
    }

    func test_secondSendWhileSending_makesNoSecondCall() async {
        let (m, calls) = make()
        review(m)
        let held = calls.enqueuePending(.adminCreateTransaction)
        let first = Task { await m.send() }
        await held.enters()
        XCTAssertEqual(m.step, .sending)
        await assertReturnsAtOnce("the second send()") { await m.send() }
        XCTAssertEqual(posts(calls).count, 1)
        held.succeed(Cents(value: 102_500))
        await first.value
        XCTAssertEqual(posts(calls).count, 1)
        XCTAssertEqual(m.step, .sent)
    }

    func test_sendAfterSent_postsNothing() async {
        let (m, calls) = make()
        review(m)
        await m.send()
        await m.send()
        XCTAssertEqual(posts(calls).count, 1)
    }

    func test_whileSending_everythingIsLocked() async {
        let (m, calls) = make()
        review(m)
        let held = calls.enqueuePending(.adminCreateTransaction)
        let first = Task { await m.send() }
        await held.enters()
        m.amountText = "99"; m.description = "x"; m.uid = "member-2"; m.type = .interest; m.businessDate = "2020-01-01"
        m.back(); m.review(); m.editEntry(); m.addAnother()
        XCTAssertEqual(m.amountText, "25.00")
        XCTAssertEqual(m.description, "Weekly allowance")
        XCTAssertEqual(m.uid, "member-1")
        XCTAssertEqual(m.type, .deposit)
        XCTAssertEqual(m.businessDate, "2026-12-20")
        XCTAssertEqual(m.step, .sending)
        XCTAssertFalse(m.canDismiss)
        held.succeed(Cents(value: 1))
        await first.value
        XCTAssertTrue(m.canDismiss)
    }

    func test_accountTypeAndFields_changeOnlyOnTheForm() {
        let (m, _) = make()
        review(m)
        m.uid = "member-2"; m.type = .interest; m.amountText = "1"; m.description = "x"; m.businessDate = "2020-01-01"
        XCTAssertEqual(m.uid, "member-1")
        XCTAssertEqual(m.type, .deposit)
        XCTAssertEqual(m.amountText, "25.00")
        m.back()
        m.uid = "member-2"
        XCTAssertEqual(m.uid, "member-2")
    }

    // MARK: keys

    func test_timeoutThenRetry_reusesKey_andIsOneAttemptEach() async {
        let (m, calls) = make()
        review(m)
        calls.enqueueError(.adminCreateTransaction, timeout)
        await m.send()
        XCTAssertEqual(posts(calls).count, 1, "no automatic resend")
        XCTAssertEqual(m.step, .failed(timeout))
        XCTAssertTrue(m.mayHaveBeenSent)
        XCTAssertEqual(m.failureMessage, unconfirmed)
        await m.send()                                         // the person taps "Try again"
        let p = posts(calls)
        XCTAssertEqual(p.count, 2)
        XCTAssertEqual(p.at(0)?.key, p.at(1)?.key, "same key on retry of unchanged input")
        XCTAssertEqual(m.step, .sent)
        XCTAssertFalse(m.mayHaveBeenSent)
        XCTAssertNil(m.earlierAttemptNote)
    }

    func test_offlineThenRetry_reusesKey() async {
        let (m, calls) = make()
        review(m)
        calls.enqueueError(.adminCreateTransaction, BankError.offline)
        await m.send()
        await m.send()
        XCTAssertEqual(Set(posts(calls).map(\.key)).count, 1)
        XCTAssertEqual(posts(calls).count, 2)
    }

    func test_refusal_isDefinite_nothingToRetry_editThenSendUsesNewKey() async {
        let (m, calls) = make()
        review(m)
        calls.enqueueError(.adminCreateTransaction, BankError.refused("Account not found."))
        await m.send()
        XCTAssertFalse(m.mayHaveBeenSent)
        XCTAssertEqual(m.failureMessage, "Account not found.")
        XCTAssertFalse(m.needsDismissWarning)
        await m.send()                                         // from a refusal, only "Edit entry" is offered
        XCTAssertEqual(posts(calls).count, 1)
        m.editEntry()
        XCTAssertEqual(m.step, .form)
        m.review()
        await m.send()
        let p = posts(calls)
        XCTAssertEqual(p.count, 2)
        XCTAssertNotEqual(p.at(0)?.key, p.at(1)?.key, "a refused key is not remembered; the resend is a new action")
    }

    func test_editAfterFailure_usesNewKey() async {
        let (m, calls) = make()
        review(m)
        calls.enqueueError(.adminCreateTransaction, timeout)
        await m.send()
        m.editEntry()
        m.amountText = "26.00"
        m.review()
        await m.send()
        let p = posts(calls)
        XCTAssertEqual(p.count, 2)
        XCTAssertNotEqual(p.at(0)?.key, p.at(1)?.key)
        XCTAssertEqual(p.at(1)?.amount, Cents(value: 2_600))
    }

    func test_goingBackAndForthWithoutAnEdit_keepsTheKeyOfAnUnknownAttempt() async {
        let (m, calls) = make()
        review(m)
        calls.enqueueError(.adminCreateTransaction, timeout)
        await m.send()
        m.editEntry()
        m.review()                                             // nothing changed
        await m.send()
        let p = posts(calls)
        XCTAssertEqual(p.count, 2)
        XCTAssertEqual(p.at(0)?.key, p.at(1)?.key)
        XCTAssertNil(m.earlierAttemptNote)
    }

    func test_changingTheAccountTypeOrDate_afterFailure_usesNewKey() async {
        for edit in [{ (m: AddTransactionModel) in m.uid = "member-2" }, { m in m.type = .interest },
                     { m in m.businessDate = "2026-12-19" }, { m in m.description = "Other" }] {
            let (m, calls) = make()
            review(m)
            calls.enqueueError(.adminCreateTransaction, timeout)
            await m.send()
            m.editEntry()
            edit(m)
            m.review()
            await m.send()
            let p = posts(calls)
            XCTAssertNotEqual(p.at(0)?.key, p.at(1)?.key)
        }
    }

    func test_addAnother_clearsTheForm_andUsesANewKey() async {
        let (m, calls) = make()
        review(m)
        await m.send()
        XCTAssertEqual(m.step, .sent)
        m.addAnother()
        XCTAssertEqual(m.step, .form)
        XCTAssertEqual(m.amountText, "")
        XCTAssertEqual(m.description, "")
        XCTAssertEqual(m.businessDate, "2026-12-20", "back to Central today")
        XCTAssertEqual(m.uid, "member-1")
        XCTAssertNil(m.sentBalanceAfter)
        review(m, "30.00", "Second")
        await m.send()
        let p = posts(calls)
        XCTAssertEqual(p.count, 2)
        XCTAssertNotEqual(p.at(0)?.key, p.at(1)?.key)
        XCTAssertEqual(p.at(1)?.amount, Cents(value: 3_000))
        XCTAssertEqual(p.at(1)?.description, "Second")
    }

    func test_addAnother_onlyAfterSuccess() async {
        let (m, calls) = make()
        review(m)
        m.addAnother()
        XCTAssertEqual(m.step, .confirm)
        calls.enqueueError(.adminCreateTransaction, BankError.refused("No."))
        await m.send()
        m.addAnother()
        XCTAssertEqual(m.amountText, "25.00")
    }

    // MARK: unknown outcomes

    func test_unknownOutcome_saysItIsNotConfirmed() async {
        for error in [timeout, .offline] {
            let (m, calls) = make()
            review(m)
            calls.enqueueError(.adminCreateTransaction, error)
            await m.send()
            XCTAssertEqual(m.failedReceipt?.title, "Not confirmed yet")
            XCTAssertEqual(m.failureMessage, unconfirmed)
            XCTAssertEqual(m.failureAnnouncement, "Not confirmed yet. " + unconfirmed)
            XCTAssertTrue(m.needsDismissWarning)
        }
    }

    func test_definiteRefusal_keepsItsOwnWords() async {
        let (m, calls) = make()
        review(m)
        calls.enqueueError(.adminCreateTransaction, BankError.refused("Account not found."))
        await m.send()
        XCTAssertEqual(m.failedReceipt?.title, "Couldn't add transaction")
        XCTAssertEqual(m.failureMessage, "Account not found.")
        XCTAssertEqual(m.failureAnnouncement, "Account not found.")
        m.editEntry()
        XCTAssertNil(m.openAttemptNote, "nothing may have been added")
    }

    /// The server answers a known key before anything else, so this refusal also settles the first try: nothing was added.
    func test_definiteRefusalOfTryAgain_readsAsAFailure() async {
        let (m, calls) = make()
        review(m)
        calls.enqueueError(.adminCreateTransaction, timeout)
        await m.send()
        XCTAssertEqual(m.failedReceipt?.title, "Not confirmed yet")
        calls.enqueueError(.adminCreateTransaction, BankError.refused("Account not found."))
        await m.send()
        XCTAssertFalse(m.mayHaveBeenSent)
        XCTAssertEqual(m.failedReceipt?.title, "Couldn't add transaction")
        XCTAssertEqual(m.failureMessage, "Account not found.")
        XCTAssertEqual(m.failureAnnouncement, "Account not found.")
        XCTAssertFalse(m.needsDismissWarning)
        m.editEntry()
        XCTAssertNil(m.openAttemptNote)
        XCTAssertNil(m.earlierAttemptNote)
        XCTAssertEqual(accountLabels(m), labelsWithBalances)
    }

    /// The edited entry was refused; the one before it is still open and keeps its own note.
    func test_definiteRefusalOfAnEditedEntry_readsAsAFailure_besideTheEarlierNote() async {
        let (m, calls) = make()
        review(m)
        calls.enqueueError(.adminCreateTransaction, timeout)
        await m.send()
        m.editEntry()
        m.amountText = "26.00"
        m.review()
        calls.enqueueError(.adminCreateTransaction, BankError.refused("Account not found."))
        await m.send()
        XCTAssertEqual(m.failedReceipt?.title, "Couldn't add transaction")
        XCTAssertEqual(m.failureMessage, "Account not found.")
        XCTAssertEqual(m.failureAnnouncement, "Account not found.")
        XCTAssertNotNil(m.earlierAttemptNote)
        XCTAssertTrue(m.needsDismissWarning)
    }

    func test_openAttemptNote_isOnTheForm_untilAnEditReplacesIt() async {
        let (m, calls) = make()
        XCTAssertNil(m.openAttemptNote)
        review(m)
        calls.enqueueError(.adminCreateTransaction, timeout)
        await m.send()
        XCTAssertNil(m.openAttemptNote, "the failed page says it in its own words")
        m.editEntry()
        let note = "Your last try may have been added. If you change anything here, it is sent as a new entry."
        XCTAssertEqual(m.openAttemptNote, note)
        XCTAssertNil(m.earlierAttemptNote)
        m.review()
        XCTAssertNil(m.openAttemptNote, "the form only")
        m.back()
        XCTAssertEqual(m.openAttemptNote, note, "still nothing changed")
        m.amountText = "26.00"
        XCTAssertNil(m.openAttemptNote)
        XCTAssertNotNil(m.earlierAttemptNote)
        m.amountText = "25.00"
        XCTAssertNil(m.openAttemptNote, "typing the old amount again is a new entry too")
    }

    func test_dismissWarning_afterTimeout_untilItIsSettled() async {
        let (m, calls) = make()
        review(m)
        XCTAssertFalse(m.needsDismissWarning)
        calls.enqueueError(.adminCreateTransaction, timeout)
        await m.send()
        XCTAssertTrue(m.needsDismissWarning)
        XCTAssertEqual(AddTransactionModel.dismissWarningText,
                       "This entry may or may not have been added. If it was, it shows in the account's history. Check the history before adding again.")
        await m.send()
        XCTAssertFalse(m.needsDismissWarning)
    }

    func test_timeoutEditSend_keepsAStandingNote_andTheWarning() async {
        let (m, calls) = make()
        review(m)
        calls.enqueueError(.adminCreateTransaction, timeout)
        await m.send()
        m.editEntry()
        m.amountText = "26.00"
        XCTAssertFalse(m.mayHaveBeenSent)
        XCTAssertEqual(m.earlierAttemptNote,
                       "An earlier entry, a deposit of $25.00 into Robin's account, may also have been added. Check Robin's history before adding again.")
        XCTAssertTrue(m.needsDismissWarning, "closing now still has an unknown outcome behind it")
        m.review()
        await m.send()
        XCTAssertEqual(m.step, .sent)
        XCTAssertNotNil(m.earlierAttemptNote, "a success under another key never settles the earlier one")
        XCTAssertFalse(m.needsDismissWarning, "done is done; the note stays on the sent screen")
        m.addAnother()
        XCTAssertNotNil(m.earlierAttemptNote)
    }

    func test_twoAbandonedAttempts_noteListsBoth() async {
        let (m, calls) = make()
        review(m)
        calls.enqueueError(.adminCreateTransaction, timeout)
        await m.send()
        m.editEntry()
        m.uid = "member-2"
        m.type = .withdrawal
        m.amountText = "5.00"
        m.review()
        calls.enqueueError(.adminCreateTransaction, BankError.offline)
        await m.send()
        m.editEntry()
        m.amountText = "6.00"
        XCTAssertEqual(m.earlierAttemptNote,
                       "Earlier entries may also have been added: a deposit of $25.00 into Robin's account; a withdrawal of $5.00 from Sam's account. Check the history of each account before adding again.")
    }

    func test_refusalOfTheNewKey_doesNotForgetAnAbandonedAttempt() async {
        let (m, calls) = make()
        review(m)
        calls.enqueueError(.adminCreateTransaction, timeout)
        await m.send()
        m.editEntry()
        m.amountText = "26.00"
        m.review()
        calls.enqueueError(.adminCreateTransaction, BankError.refused("No."))
        await m.send()
        XCTAssertNotNil(m.earlierAttemptNote)
    }

    func test_dismissRules() async {
        let (m, calls) = make()
        XCTAssertTrue(m.canDismiss)
        review(m)
        let held = calls.enqueuePending(.adminCreateTransaction)
        let t = Task { await m.send() }
        await held.enters()
        XCTAssertFalse(m.canDismiss)
        XCTAssertFalse(m.needsDismissWarning, "while sending the sheet cannot be closed at all")
        held.succeed(Cents(value: 1))
        await t.value
        XCTAssertTrue(m.canDismiss)
    }

    // MARK: fix round 1

    func test_signInRefusalOnTryAgain_doesNotSettleAnUnknownAttempt() async {
        let (m, calls) = make()
        review(m)
        calls.enqueueError(.adminCreateTransaction, timeout)
        await m.send()
        calls.enqueueError(.adminCreateTransaction, BankError.notSignedIn)
        await m.send()
        XCTAssertTrue(m.mayHaveBeenSent)
        XCTAssertTrue(m.needsDismissWarning)
        XCTAssertEqual(m.failureMessage, unconfirmed, "the sign-in answer says nothing about the first attempt")
        await m.send()
        let p = posts(calls)
        XCTAssertEqual(p.count, 3)
        XCTAssertEqual(Set(p.map(\.key)).count, 1)
        XCTAssertEqual(m.step, .sent)
        XCTAssertNil(m.earlierAttemptNote)
    }

    func test_signInRefusalOnAFirstSend_isDefinite() async {
        let (m, calls) = make()
        review(m)
        calls.enqueueError(.adminCreateTransaction, BankError.managersOnly)
        await m.send()
        XCTAssertFalse(m.mayHaveBeenSent)
        XCTAssertFalse(m.needsDismissWarning)
    }

    func test_confirmationAndCall_comeFromTheSameValues() async {
        let (m, calls) = make(uid: "member-2")
        m.type = .withdrawal
        m.businessDate = "2026-11-20"
        review(m, "15.50", "Books")
        XCTAssertEqual(m.reviewReceipt?.amount, Cents(value: 1_550))
        XCTAssertEqual(m.reviewReceipt?.lines.prefix(4).map(\.value), ["Sam", "Withdrawal", "Books", "Nov 20, 2026"])
        await m.send()
        let p = posts(calls)
        XCTAssertEqual(p.count, 1)
        XCTAssertEqual(p.at(0)?.uid, "member-2")
        XCTAssertEqual(p.at(0)?.type, .withdrawal)
        XCTAssertEqual(p.at(0)?.amount, Cents(value: 1_550))
        XCTAssertEqual(p.at(0)?.date, "2026-11-20")
    }

    func test_changingOnlyTheTypeOrOnlyTheDate_afterAnUnknownOutcome_keepsTheNoteAndWarning() async {
        let edits: [(String, (AddTransactionModel) -> Void)] = [
            ("account", { $0.uid = "member-2" }), ("type", { $0.type = .interest }),
            ("date", { $0.businessDate = "2026-12-19" }), ("description", { $0.description = "Other" })]
        for (what, edit) in edits {
            let (m, calls) = make()
            review(m)
            calls.enqueueError(.adminCreateTransaction, timeout)
            await m.send()
            m.editEntry()
            edit(m)
            XCTAssertNotNil(m.earlierAttemptNote, what)
            XCTAssertTrue(m.needsDismissWarning, what)
        }
    }

    func test_addAnother_afterABackDatedEntry_isCentralTodayAgain() async {
        let (m, _) = make()
        m.businessDate = "2026-11-15"
        review(m)
        await m.send()
        m.addAnother()
        XCTAssertEqual(m.businessDate, "2026-12-20")
    }

    func test_withdrawalNote_whenTheHouseIsNotKnown_isHedged() {
        let (m, _) = make(houseUid: nil)
        m.type = .withdrawal
        review(m, "15.00")
        XCTAssertEqual(m.confirmationNotes, ["Unless this is the house account, the same amount is also added to the house account."])
    }

    func test_returnKey_reviewsFromTheFormOnly() async {
        let (m, calls) = make()
        XCTAssertFalse(m.returnKeyReviews, "empty form")
        fill(m)
        XCTAssertTrue(m.returnKeyReviews)
        m.review()
        XCTAssertEqual(m.step, .confirm)
        XCTAssertFalse(m.returnKeyReviews, "a held Return must not go on from Review to Add entry")
        await m.send()
        XCTAssertEqual(posts(calls).count, 1)
        XCTAssertEqual(m.step, .sent)
        XCTAssertFalse(m.returnKeyReviews, "nor from Add entry to Done")
    }
}

/// A page clock that has moved on by a second at every reading, so that no page's short wait is felt.
func alwaysLater() -> () -> ContinuousClock.Instant {
    var now = ContinuousClock.now
    return { now += .seconds(1); return now }
}

extension Array {
    /// A missing element reads as nil, so a wrong count fails an assertion instead of trapping.
    func at(_ i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

extension PendingCall {
    /// Waits up to about two seconds for the call to arrive; one that never does is a failed assertion, not a hang.
    func enters(file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<2_000 where !hasEntered { try? await Task.sleep(nanoseconds: 1_000_000) }
        XCTAssertTrue(hasEntered, "the call never reached the bank", file: file, line: line)
    }
}
