import XCTest
@testable import BankCore

/// What the confirmation pages of the three sending sheets say.
@MainActor
final class ReceiptTests: XCTestCase {
    private let us = Locale(identifier: "en_US")
    /// 2026-12-20 12:00 Central (18:00 UTC).
    private let noon = Date(timeIntervalSince1970: 1_797_789_600)
    private let timeout = BankError.retryable(code: "deadline-exceeded", message: "The request took too long. Send the same request again.")

    private func cents(_ value: Int) -> Cents { Cents(value: value) }
    private func account(_ id: String, _ name: String, balance: Int = 100_000, held: Int = 2_000) -> Account {
        Account(id: id, displayName: name, email: "\(id)@example.com", balance: cents(balance), held: cents(held))
    }
    private var accounts: [Account] { [account("member-1", "Robin"), account("member-2", "Sam"), account("manager-1", "Pat", balance: 0, held: 0)] }
    private func line(_ label: String, _ value: String) -> Receipt.Line { Receipt.Line(label: label, value: value) }

    // MARK: Add transaction

    private func makeAdd(_ type: EntryType = .deposit, _ amount: String = "25.00", _ text: String = "Weekly allowance")
        -> (AddTransactionModel, FakeBankCalling) {
        let calls = FakeBankCalling(), when = noon
        let m = AddTransactionModel(accounts: accounts, uid: "member-1", houseUid: "manager-1", calls: calls, now: { when },
                                    monotonic: alwaysLater(), locale: us)
        m.type = type
        m.amountText = amount
        m.description = text
        return (m, calls)
    }
    private func labels(_ receipt: Receipt?) -> [String] { receipt?.lines.map(\.label) ?? [] }

    func test_review_deposit() {
        let (m, _) = makeAdd(.deposit, "25.00", "  Weekly allowance \n")
        m.review()
        XCTAssertEqual(m.reviewReceipt, Receipt(
            title: "Review transaction", amount: cents(2_500), direction: .credit, tone: .moneyIn,
            lines: [line("Account", "Robin"), line("Type", "Deposit"), line("Description", "Weekly allowance"),
                    line("Date", "Dec 20, 2026"), line("Available now", "$980.00")],
            notes: []))
    }

    func test_sent_deposit() async {
        let (m, calls) = makeAdd(.deposit, "25.00", "  Weekly allowance \n")
        calls.enqueue(.adminCreateTransaction, cents(102_500))
        m.review()
        await m.send()
        XCTAssertEqual(m.sentReceipt, Receipt(
            title: "Transaction added", amount: cents(2_500), direction: .credit, tone: .moneyIn,
            lines: [line("Account", "Robin"), line("Type", "Deposit"), line("Description", "Weekly allowance"),
                    line("Date", "Dec 20, 2026"), line("Balance after", "$1,025.00")],
            notes: []))
    }

    func test_withdrawal_serviceCharge_andInterest_haveTheirOwnSignAndTone() async {
        for (type, title, direction, tone) in [(EntryType.withdrawal, "Withdrawal", Direction.debit, EntryTone.moneyOut),
                                               (.serviceCharge, "Service charge", .debit, .moneyOut),
                                               (.interest, "Interest", .credit, .interest)] {
            let (m, _) = makeAdd(type)
            m.review()
            let review = m.reviewReceipt
            await m.send()
            for receipt in [review, m.sentReceipt] {
                XCTAssertEqual(receipt?.direction, direction, title)
                XCTAssertEqual(receipt?.tone, tone, title)
                XCTAssertEqual(receipt?.lines.at(1), line("Type", title))
            }
        }
    }

    func test_review_carriesTheNotes_ofAWithdrawal() {
        let (m, _) = makeAdd(.withdrawal)
        XCTAssertEqual(m.reviewReceipt?.notes, ["The same amount is added to the house account."])
    }

    func test_noDescription_leavesItsLineOut() async {
        let (m, _) = makeAdd(.deposit, "25.00", "  \n")
        m.review()
        XCTAssertEqual(labels(m.reviewReceipt), ["Account", "Type", "Date", "Available now"])
        await m.send()
        XCTAssertEqual(labels(m.sentReceipt), ["Account", "Type", "Date", "Balance after"])
    }

    func test_unknownBalanceAfter_leavesItsLineOut_andABalanceOfZeroIsShown() {
        let (m, _) = makeAdd()
        let sent = AddTransactionModel.Attempt(uid: "member-1", type: .deposit, amount: cents(2_500), date: "2026-12-20", description: nil)
        XCTAssertEqual(labels(m.receipt(for: sent, balanceAfter: nil)), ["Account", "Type", "Date"])
        XCTAssertEqual(m.receipt(for: sent, balanceAfter: cents(0)).lines.last, line("Balance after", "$0.00"))
    }

    func test_unknownAccount_leavesItsLinesOut() {
        let m = AddTransactionModel(accounts: accounts, uid: "gone", calls: FakeBankCalling(), now: { [noon] in noon }, locale: us)
        m.amountText = "25.00"
        XCTAssertEqual(labels(m.reviewReceipt), ["Type", "Date"])
    }

    func test_review_isNilWithoutAValidAmount() {
        let (m, _) = makeAdd(.deposit, "")
        XCTAssertNil(m.reviewReceipt)
        for bad in ["abc", "0", "1.005", "1000000.01"] {
            m.amountText = bad
            XCTAssertNil(m.reviewReceipt, bad)
        }
    }

    /// The receipt is the attempt that was sent, whatever the form holds.
    func test_sent_isBuiltFromWhatWasSent_notFromTheForm() async {
        let (m, calls) = makeAdd()
        calls.enqueue(.adminCreateTransaction, cents(102_500))
        m.review()
        await m.send()
        let before = m.sentReceipt
        XCTAssertNotNil(before)
        m.uid = "member-2"; m.type = .withdrawal; m.amountText = "9.00"; m.description = "Other"; m.businessDate = "2026-12-01"
        XCTAssertEqual(m.sentReceipt, before)

        let other = AddTransactionModel.Attempt(uid: "member-2", type: .interest, amount: cents(146), date: "2026-12-01", description: "Late interest")
        XCTAssertEqual(m.receipt(for: other, balanceAfter: cents(5_146)), Receipt(
            title: "Transaction added", amount: cents(146), direction: .credit, tone: .interest,
            lines: [line("Account", "Sam"), line("Type", "Interest"), line("Description", "Late interest"),
                    line("Date", "Dec 1, 2026"), line("Balance after", "$51.46")],
            notes: []), "the form still holds Robin's deposit")
    }

    func test_addAnother_endsTheSentReceipt() async {
        let (m, _) = makeAdd()
        m.review()
        await m.send()
        XCTAssertNotNil(m.sentReceipt)
        m.addAnother()
        XCTAssertNil(m.sentReceipt)
    }

    /// No sign and no money colour: the page must not look like money moved.
    func test_failed_saysWhatWasTried_andIsNilOtherwise() async {
        let (m, calls) = makeAdd(.withdrawal)
        calls.enqueueError(.adminCreateTransaction, BankError.managersOnly)
        XCTAssertNil(m.failedReceipt)
        m.review()
        XCTAssertNil(m.failedReceipt)
        await m.send()
        XCTAssertEqual(m.failedReceipt, Receipt(
            title: "Couldn't add transaction", amount: cents(2_500), direction: nil, tone: .plain,
            lines: [line("Account", "Robin"), line("Type", "Withdrawal"), line("Description", "Weekly allowance"),
                    line("Date", "Dec 20, 2026"), line("Available now", "$980.00")],
            notes: []), "no note: nothing was added to the house account")
        XCTAssertNil(m.sentReceipt)
        m.editEntry()
        XCTAssertNil(m.failedReceipt)
        m.review()
        await m.send()
        XCTAssertNil(m.failedReceipt)
        XCTAssertNotNil(m.sentReceipt)
    }

    func test_failed_withAnUnknownOutcome_isNotConfirmed_neitherAddedNorRefused() async {
        let (m, calls) = makeAdd(.withdrawal)
        calls.enqueueError(.adminCreateTransaction, timeout)
        m.review()
        await m.send()
        XCTAssertEqual(m.failedReceipt, Receipt(
            title: "Not confirmed yet", amount: cents(2_500), direction: nil, tone: .plain,
            lines: [line("Account", "Robin"), line("Type", "Withdrawal"), line("Description", "Weekly allowance"),
                    line("Date", "Dec 20, 2026")],
            notes: []))
    }

    // MARK: the accounts are as they were when the sheet opened

    func test_availableNow_isLeftOut_onceTheSheetHasSentAnEntry() async {
        let (m, calls) = makeAdd()
        m.review()
        XCTAssertEqual(labels(m.reviewReceipt).last, "Available now", "the first review")
        await m.send()
        m.addAnother()
        m.uid = "member-2"
        m.amountText = "5.00"
        m.review()
        XCTAssertEqual(labels(m.reviewReceipt), ["Account", "Type", "Date"])
        calls.enqueueError(.adminCreateTransaction, BankError.managersOnly)
        await m.send()
        XCTAssertEqual(labels(m.failedReceipt), ["Account", "Type", "Date"])
    }

    func test_availableNow_isLeftOut_whileAnAttemptMayHaveGoneThrough() async {
        let (m, calls) = makeAdd()
        calls.enqueueError(.adminCreateTransaction, timeout)
        m.review()
        await m.send()
        XCTAssertEqual(labels(m.failedReceipt), ["Account", "Type", "Description", "Date"])
        m.editEntry()
        m.review()
        XCTAssertEqual(labels(m.reviewReceipt), ["Account", "Type", "Description", "Date"], "the same entry again")
        m.back()
        m.amountText = "26.00"
        m.review()
        XCTAssertEqual(labels(m.reviewReceipt), ["Account", "Type", "Description", "Date"], "another entry")
    }

    // MARK: a second entry from the same sheet

    private var samsInterest: Receipt {
        Receipt(title: "Transaction added", amount: cents(146), direction: .credit, tone: .interest,
                lines: [line("Account", "Sam"), line("Type", "Interest"), line("Description", "Late interest"),
                        line("Date", "Dec 1, 2026"), line("Balance after", "$51.46")],
                notes: [])
    }
    private func fillSamsInterest(_ m: AddTransactionModel) {
        m.uid = "member-2"; m.type = .interest; m.amountText = "1.46"; m.description = "Late interest"; m.businessDate = "2026-12-01"
    }

    func test_sent_afterAnUnknownOutcomeAndAnEdit_isTheSecondEntry() async {
        let (m, calls) = makeAdd()
        calls.enqueueError(.adminCreateTransaction, timeout)
        calls.enqueue(.adminCreateTransaction, cents(5_146))
        m.review()
        await m.send()
        m.editEntry()
        fillSamsInterest(m)
        m.review()
        await m.send()
        XCTAssertEqual(m.sentReceipt, samsInterest)
        XCTAssertNotNil(m.earlierAttemptNote)
    }

    func test_sent_afterAddAnother_isTheSecondEntry() async {
        let (m, calls) = makeAdd()
        calls.enqueue(.adminCreateTransaction, cents(102_500))
        calls.enqueue(.adminCreateTransaction, cents(5_146))
        m.review()
        await m.send()
        m.addAnother()
        fillSamsInterest(m)
        m.review()
        await m.send()
        XCTAssertEqual(m.sentReceipt, samsInterest)
    }

    func test_add_sentReceipt_isNilBeforeSuccess() async {
        let (m, calls) = makeAdd()
        XCTAssertNil(m.sentReceipt)
        m.review()
        XCTAssertNil(m.sentReceipt)
        let pending = calls.enqueuePending(.adminCreateTransaction)
        let sending = Task { await m.send() }
        while m.step != .sending { await Task.yield() }
        XCTAssertNil(m.sentReceipt)
        pending.succeed(cents(102_500))
        await sending.value
        XCTAssertNotNil(m.sentReceipt)
    }

    // MARK: Request withdrawal

    func test_requestSent() async {
        let calls = FakeBankCalling()
        let m = RequestWithdrawalModel(available: cents(98_000), calls: calls, locale: us)
        m.amountText = "20.00"
        m.description = "  Birthday gift "
        XCTAssertNil(m.sentReceipt)
        calls.enqueueError(.createWithdrawalRequest, timeout)
        await m.send()
        XCTAssertNil(m.sentReceipt, "after a failure")
        await m.send()
        let sent = Receipt(title: "Request sent", amount: cents(2_000), direction: nil, tone: .asked,
                           lines: [line("For", "Birthday gift"), line("Status", "Waiting for your banker")], notes: [])
        XCTAssertEqual(m.sentReceipt, sent)
        m.amountText = "9.00"; m.description = "Other"
        XCTAssertEqual(m.sentReceipt, sent)
    }

    // MARK: Reverse

    private func makeReverse(_ type: EntryType = .withdrawal, _ direction: Direction = .debit, uid: String = "member-1")
        -> (ReverseModel, FakeBankCalling) {
        let calls = FakeBankCalling()
        let row = LedgerRow(id: "key-9_0", userId: uid, amount: cents(1_500), direction: direction, type: type, rawType: type.rawValue,
                            description: "Books", timestamp: noon, businessDate: "2026-11-20", transferId: "key-9", balanceAfter: nil,
                            requestId: nil, reverses: nil, reversedBy: nil)
        return (ReverseModel(row: row, calls: calls, accounts: accounts, houseUid: "manager-1"), calls)
    }

    func test_reversedWithdrawal() async {
        let (m, _) = makeReverse()
        m.reason = " Entered twice "
        await m.send()
        let sent = Receipt(
            title: "Entry reversed", amount: cents(1_500), direction: .credit, tone: .correction,
            lines: [line("Account", "Robin"), line("Original entry", "Withdrawal"), line("Original date", "Nov 20, 2026"),
                    line("Reason", "Entered twice")],
            notes: ["It also reversed the matching deposit in the house account."])
        XCTAssertEqual(m.sentReceipt, sent)
        m.reason = "Other"
        XCTAssertEqual(m.sentReceipt, sent)
    }

    func test_reversedDeposit_leavingAnAccountBelowZero() async {
        let (m, calls) = makeReverse(.deposit, .credit)
        calls.enqueue(.reverseTransaction, ["member-1"])
        m.reason = "Entered twice"
        await m.send()
        XCTAssertEqual(m.sentReceipt?.direction, .debit)
        XCTAssertEqual(m.sentReceipt?.tone, .correction)
        XCTAssertEqual(m.sentReceipt?.notes, [], "the warning is a banner of its own, not a note")
        XCTAssertEqual(m.negativeNotes, ["Robin's balance is now below zero."])
    }

    func test_reversed_unknownAccount_leavesItsLineOut() async {
        let (m, _) = makeReverse(uid: "gone")
        m.reason = "Entered twice"
        await m.send()
        XCTAssertEqual(labels(m.sentReceipt), ["Original entry", "Original date", "Reason"])
    }

    func test_reverse_sentReceipt_isNilBeforeSuccess_andAfterAFailure() async {
        let (m, calls) = makeReverse()
        m.reason = "Entered twice"
        XCTAssertNil(m.sentReceipt)
        calls.enqueueError(.reverseTransaction, timeout)
        await m.send()
        XCTAssertNil(m.sentReceipt)
    }
}
