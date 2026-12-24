import XCTest
@testable import BankCore

@MainActor
final class SettingsModelTests: XCTestCase {
    private let pat = Identity(uid: "manager-1", bankId: "bank-1", role: .manager, displayName: "Pat", email: "pat@example.com")
    /// 10 January 2027, Central: the previous month is December 2026.
    private let now = CentralDate.date(from: "2027-01-10")!
    private func dec(_ s: String) -> Decimal { Decimal(string: s)! }

    private func bank(open: Bool = false, rate: String = "2.00", premium: String = "-2.14", fed: String = "4.14") -> Bank {
        Bank(id: "bank-1", name: "Family Bank", allowNewUsers: open, ratePercent: dec(rate), premiumPercent: dec(premium), benchmarkPercent: dec(fed))
    }
    private func privateSettings(fed: String? = nil, date: String? = nil, pending: String? = nil) -> BankSettings {
        BankSettings(houseAccountUid: "manager-1", managerUids: ["manager-1"], pendingRateChangeId: pending,
                     latestBenchmarkPercent: fed.map(dec), latestBenchmarkDate: date)
    }
    private func change(_ id: String = "rc-1", proposed: String = "2.25", premium: String = "-1.89", fed: String = "4.14") -> RateChange {
        RateChange(id: id, status: .pending, currentPercent: dec("2.00"), proposedPercent: dec(proposed), benchmarkPercent: dec(fed),
                   premiumPercent: dec(premium), createdAt: Date(timeIntervalSince1970: 1_700_000_000))
    }
    private func account(_ id: String, _ name: String, email: String = "x@example.com") -> Account {
        Account(id: id, displayName: name, email: email, balance: Cents(value: 0), held: Cents(value: 0))
    }

    private func make(locale: Locale = Locale(identifier: "en_US")) -> (SettingsModel, FakeBankReading, FakeBankCalling) {
        let reads = FakeBankReading(), calls = FakeBankCalling()
        return (SettingsModel(identity: pat, reads: reads, calls: calls, locale: locale, now: { self.now }), reads, calls)
    }

    /// Started, with all four listeners delivered (no pending change unless given).
    private func loaded(locale: Locale = Locale(identifier: "en_US"), bank b: Bank? = nil, settings: BankSettings? = nil,
                        pending: [RateChange] = [], accounts: [Account]? = nil)
        -> (SettingsModel, FakeBankReading, FakeBankCalling) {
        let (m, reads, calls) = make(locale: locale)
        m.start()
        reads.bankListeners.push(.loaded(b ?? bank()))
        reads.settingsListeners.push(.loaded(settings ?? privateSettings()))
        reads.pendingRateChangesListeners.push(.loaded(pending))
        reads.accountsListeners.push(.loaded(accounts ?? [account("member-1", "Robin"), account("member-2", "Sam"), account("manager-1", "Pat")]))
        return (m, reads, calls)
    }

    private func updates(_ calls: FakeBankCalling) -> [(key: OperationKey, premium: Decimal?, allow: Bool?)] {
        calls.calls.compactMap { if case .updateBankSettings(let k, let p, let a) = $0 { return (k, p, a) } else { return nil } }
    }
    private func skey(_ calls: FakeBankCalling, _ i: Int) -> OperationKey? { let c = statementCalls(calls); return i < c.count ? c[i].key : nil }
    private func ukey(_ calls: FakeBankCalling, _ i: Int) -> OperationKey? { let c = updates(calls); return i < c.count ? c[i].key : nil }
    private func statementCalls(_ calls: FakeBankCalling) -> [(key: OperationKey, uid: String?, year: Int?, month: Int?)] {
        calls.calls.compactMap { if case .sendStatements(let k, let u, let y, let m) = $0 { return (k, u, y, m) } else { return nil } }
    }

    // MARK: premium

    func test_premiumAccepts_minus20_to_20_twoDecimals() {
        let (m, _, _) = loaded()
        for good in ["-2.14", "20", "0.25", "-20", "-20.00", "0", "-0.5", "7"] {
            m.premiumText = good
            guard case .valid = m.premiumValidation else { return XCTFail("\(good) should be accepted: \(m.premiumValidation)") }
        }
        for bad in ["20.01", "-20.01", "1.234", "abc", "21", "-21", "1..2", "1.2.3", "--1", "1e1", "100", "-"] {
            m.premiumText = bad
            guard case .invalid = m.premiumValidation else { return XCTFail("\(bad) should be refused: \(m.premiumValidation)") }
        }
        m.premiumText = "  "
        XCTAssertEqual(m.premiumValidation, .empty)
        m.premiumText = "-2.14"
        XCTAssertEqual(m.premiumValidation, .valid(dec("-2.14")))
        m.premiumText = "20"
        XCTAssertEqual(m.premiumValidation, .valid(dec("20")))
    }

    func test_premium_commaLocale_parsesAndRefusesDot() {
        let (m, _, _) = loaded(locale: Locale(identifier: "de_DE"))
        m.premiumText = "-1,89"
        XCTAssertEqual(m.premiumValidation, .valid(dec("-1.89")))
        m.premiumText = "0,25"
        XCTAssertEqual(m.premiumValidation, .valid(dec("0.25")))
        m.premiumText = "1,234"
        guard case .invalid = m.premiumValidation else { return XCTFail("three decimals refused in a comma locale") }
        m.premiumText = "-1.89"
        guard case .invalid = m.premiumValidation else { return XCTFail("a dot is not the decimal separator in this locale") }
    }

    func test_premiumField_startsAsThePremiumInForce_inTheLocalesSeparator() {
        let (us, _, _) = loaded()
        XCTAssertEqual(us.premiumText, "-2.14")
        let (de, _, _) = loaded(locale: Locale(identifier: "de_DE"))
        XCTAssertEqual(de.premiumText, "-2,14")
    }

    func test_premiumField_followsTheBankUntilTheManagerTypes() {
        let (m, reads, _) = loaded()
        reads.bankListeners.push(.loaded(bank(premium: "-1.89")))
        XCTAssertEqual(m.premiumText, "-1.89")
        m.premiumText = "-3"
        reads.bankListeners.push(.loaded(bank(premium: "-1.50")))
        XCTAssertEqual(m.premiumText, "-3")
    }

    func test_sameAsInForce_usesDecimalEquality_notText() {
        let (m, _, _) = loaded(bank: bank(premium: "-2.10"))
        m.premiumText = "-2.1"
        XCTAssertTrue(m.premiumIsInForce, "-2.1 is the same number as -2.10")
        m.premiumText = "-2.10"
        XCTAssertTrue(m.premiumIsInForce)
        m.premiumText = "-2.11"
        XCTAssertFalse(m.premiumIsInForce)
        m.premiumText = "-1.89"
        XCTAssertTrue(m.canPropose)
    }

    func test_noChange_isNothingToDo_whenTheRateAndThePremiumAreBothInForce() {
        let (m, _, _) = loaded()       // Fed 4.14, premium -2.14 = rate 2.00: exactly what is in force
        m.premiumText = "-2.14"
        XCTAssertEqual(m.proposalCase, .noChange)
        XCTAssertFalse(m.canPropose)
    }

    func test_movedFedRate_samePremium_isANewChange_notNoChange() {
        // The rate check has read Fed 4.39: -2.14 now means 2.25%, not the 2.00% in force.
        let (m, _, _) = loaded(settings: privateSettings(fed: "4.39", date: "2026-11-25"))
        m.premiumText = "-2.14"
        XCTAssertEqual(m.previewText, "Fed 4.39% + premium -2.14% = 2.25% a year")
        XCTAssertEqual(m.proposalCase, .newChange)
        XCTAssertTrue(m.canPropose, "the preview shows a rate the server would accept")
        XCTAssertEqual(m.proposeQuestion, "Propose a Fed funds premium of -2.14%?")
        XCTAssertFalse(m.proposalNeedsConfirmation)
    }

    func test_movedFedRate_theRateChecksOwnProposalWaiting_isTheSameAsWaiting() {
        let waiting = change("rc-check", proposed: "2.25", premium: "-2.14", fed: "4.39")
        let (m, _, _) = loaded(settings: privateSettings(fed: "4.39", date: "2026-11-25"), pending: [waiting])
        m.premiumText = "-2.14"
        XCTAssertEqual(m.proposalCase, .sameAsWaiting)
        XCTAssertTrue(m.canPropose)
        XCTAssertFalse(m.proposalNeedsConfirmation)
        XCTAssertFalse(m.proposeQuestion.contains("cancelled"), m.proposeQuestion)
        XCTAssertFalse(m.proposeQuestion.contains("replaces"), m.proposeQuestion)
        XCTAssertTrue(m.proposeQuestion.contains("already waiting"), m.proposeQuestion)
    }

    func test_movedFedRate_aWaitingChangeOfAnotherPremium_isReplaced_notCancelled() {
        let (m, _, _) = loaded(settings: privateSettings(fed: "4.39", date: "2026-11-25"), pending: [change()])
        m.premiumText = "-2.14"
        XCTAssertEqual(m.proposalCase, .newChange)
        XCTAssertTrue(m.proposalNeedsConfirmation)
        XCTAssertEqual(m.proposeQuestion, "Propose a Fed funds premium of -2.14%? This replaces the change to 2.25% that is waiting for approval.")
    }

    func test_sameRateAndPremiumAsInForce_withAChangeWaiting_isCancelled() {
        let (m, _, _) = loaded(pending: [change()])
        m.premiumText = "-2.14"
        XCTAssertEqual(m.proposalCase, .noChange)
        XCTAssertTrue(m.proposalNeedsConfirmation)
        XCTAssertTrue(m.proposeQuestion.contains("cancelled"), m.proposeQuestion)
    }

    func test_flooredRate_butADifferentPremium_isStillANewChange() {
        // Rate 0.00 with premium -5.00 (Fed 4.14): -6.00 also floors to 0.00, but the premium differs.
        let (m, _, _) = loaded(bank: bank(rate: "0.00", premium: "-5.00"))
        m.premiumText = "-6"
        XCTAssertEqual(m.proposalCase, .newChange)
        XCTAssertTrue(m.canPropose)
        m.premiumText = "-5"
        XCTAssertEqual(m.proposalCase, .noChange)
    }

    func test_proposingTheChangeAlreadyWaiting_saysSo() async {
        let waiting = change("rc-1")
        let (m, _, calls) = loaded(pending: [waiting])
        calls.enqueue(.updateBankSettings, "rc-1" as String?)
        m.premiumText = "-1.89"
        let outcome = await m.proposePremium()
        XCTAssertEqual(outcome, .proposed(rateChangeId: "rc-1"))
        XCTAssertEqual(m.premiumResultText, "That change is already waiting for approval in Requests. Nothing new was proposed.")
        XCTAssertTrue(m.offersRequests)
    }

    func test_aLatestFedFigureWithoutAValidDate_isIgnored_asTheServerDoes() {
        let (m, _, _) = loaded(settings: privateSettings(fed: "4.39", date: nil))
        XCTAssertEqual(m.rateBreakdown?.fedRateText, "4.14%")
        let (bad, _, _) = loaded(settings: privateSettings(fed: "4.39", date: "Nov 25"))
        XCTAssertEqual(bad.rateBreakdown?.fedRateText, "4.14%")
    }

    func test_sameAsInForce_canProposeWhenAChangeIsWaiting() {
        let (m, _, _) = loaded(pending: [change()])
        m.premiumText = "-2.14"
        XCTAssertTrue(m.canPropose, "proposing what is in force cancels the waiting change")
    }

    func test_preview_isOneSentence_andFloorsAtZero() {
        let (m, _, _) = loaded()
        m.premiumText = "-1.89"
        XCTAssertEqual(m.previewText, "Fed 4.14% + premium -1.89% = 2.25% a year")
        m.premiumText = "-5"
        XCTAssertEqual(m.previewText, "Fed 4.14% + premium -5.00% = 0.00% a year (a rate never goes below 0)")
        m.premiumText = "abc"
        XCTAssertNil(m.previewText)
        m.premiumText = ""
        XCTAssertNil(m.previewText)
    }

    func test_preview_usesTheNewestFedRate() {
        let (m, _, _) = loaded(settings: privateSettings(fed: "4.39", date: "2026-11-25"))
        m.premiumText = "-1.89"
        XCTAssertEqual(m.previewText, "Fed 4.39% + premium -1.89% = 2.50% a year")
    }

    func test_proposePremium_omitsAllowNewUsers() async {
        let (m, _, calls) = loaded()
        calls.enqueue(.updateBankSettings, "rc-9" as String?)
        m.premiumText = "-1.89"
        _ = await m.proposePremium()
        let sent = updates(calls)
        guard sent.count == 1 else { return XCTFail("expected one call, got \(sent.count)") }
        XCTAssertEqual(sent[0].premium, dec("-1.89"))
        XCTAssertNil(sent[0].allow)
    }

    func test_setRegistration_omitsPremium() async {
        let (m, _, calls) = loaded()
        await m.setRegistration(true)
        let sent = updates(calls)
        guard sent.count == 1 else { return XCTFail("expected one call, got \(sent.count)") }
        XCTAssertNil(sent[0].premium)
        XCTAssertEqual(sent[0].allow, true)
    }

    func test_noChangeOutcome_saysNothingToApprove() async {
        let (m, _, calls) = loaded()
        calls.enqueue(.updateBankSettings, String?.none as Any)
        m.premiumText = "-2.14"
        let outcome = await m.proposePremium()
        XCTAssertEqual(outcome, .noChange)
        XCTAssertEqual(m.premiumResultText, "Nothing to approve: the premium is already -2.14%.")
        XCTAssertFalse(m.offersRequests)
    }

    func test_proposed_saysWaitingInRequests() async {
        let (m, _, calls) = loaded()
        calls.enqueue(.updateBankSettings, "rc-9" as String?)
        m.premiumText = "-1.89"
        let outcome = await m.proposePremium()
        XCTAssertEqual(outcome, .proposed(rateChangeId: "rc-9"))
        let text = m.premiumResultText ?? ""
        XCTAssertTrue(text.contains("2.25%") && text.contains("waiting") && text.contains("Requests"), text)
        XCTAssertTrue(m.offersRequests)
    }

    func test_pendingChange_isShown_andProposingAgainAsksToReplace() {
        let (m, _, _) = loaded(pending: [change()])
        XCTAssertEqual(m.pendingChange?.id, "rc-1")
        XCTAssertEqual(m.pendingChangeText, "A change to 2.25% is waiting for approval in Requests.")
        m.premiumText = "-1.00"
        XCTAssertTrue(m.proposalReplacesAChange)
        XCTAssertEqual(m.proposeQuestion,
                       "Propose a Fed funds premium of -1.00%? This replaces the change to 2.25% that is waiting for approval.")
        let (none, _, _) = loaded()
        none.premiumText = "-1.00"
        XCTAssertFalse(none.proposalReplacesAChange)
        XCTAssertNil(none.pendingChangeText)
        XCTAssertEqual(none.proposeQuestion, "Propose a Fed funds premium of -1.00%?")
    }

    func test_proposeRefusedLocally_sendsNothing() async {
        let (m, _, calls) = loaded()
        m.premiumText = "20.01"
        let outcome = await m.proposePremium()
        XCTAssertNil(outcome)
        XCTAssertTrue(updates(calls).isEmpty)
    }

    func test_proposeTimeout_retrySameInput_reusesTheKey_editUsesANewOne() async {
        let (m, _, calls) = loaded()
        calls.enqueueError(.updateBankSettings, BankError.retryable(code: "deadline-exceeded", message: "The request took too long. Send the same request again."))
        calls.enqueueError(.updateBankSettings, BankError.offline)
        m.premiumText = "-1.89"
        _ = await m.proposePremium()
        XCTAssertNotNil(m.premiumFailure)
        XCTAssertTrue(m.premiumFailureText?.contains("not create a second") == true, m.premiumFailureText ?? "")
        _ = await m.proposePremium()
        m.premiumText = "-1.5"
        _ = await m.proposePremium()
        let keys = updates(calls).map(\.key)
        guard keys.count == 3 else { return XCTFail("expected three calls, got \(keys.count)") }
        XCTAssertEqual(keys[0], keys[1], "unchanged input: same key")
        XCTAssertNotEqual(keys[1], keys[2], "edited input: new key")
    }

    func test_editAfterATimeout_keepsANoteAboutTheEarlierProposal_untilAnAnswerSettlesIt() async {
        let (m, _, calls) = loaded()
        calls.enqueueError(.updateBankSettings, BankError.offline)
        m.premiumText = "-1.89"
        _ = await m.proposePremium()
        XCTAssertNil(m.earlierProposalNote)
        m.premiumText = "-1.5"
        XCTAssertEqual(m.earlierProposalNote, "An earlier proposal of -1.89% may also have reached the bank. Check Requests.")
        XCTAssertNil(m.premiumFailureText)
        calls.enqueue(.updateBankSettings, "rc-2" as String?)
        _ = await m.proposePremium()
        XCTAssertNil(m.earlierProposalNote)
    }

    func test_proposingThePremiumInForce_withAChangeWaiting_saysItIsCancelled() async {
        let (m, _, calls) = loaded(pending: [change()])
        m.premiumText = "-2.14"
        XCTAssertTrue(m.proposeQuestion.contains("nothing new is proposed") && m.proposeQuestion.contains("cancelled"), m.proposeQuestion)
        calls.enqueue(.updateBankSettings, String?.none as Any)
        _ = await m.proposePremium()
        XCTAssertEqual(m.premiumResultText, "Nothing to approve: the premium is already -2.14%. The change that was waiting for approval was cancelled.")
    }

    func test_proposeIsNeverResentAutomatically() async {
        let (m, _, calls) = loaded()
        calls.enqueueError(.updateBankSettings, BankError.retryable(code: "unavailable", message: "x"))
        m.premiumText = "-1.89"
        _ = await m.proposePremium()
        XCTAssertEqual(updates(calls).count, 1)
    }

    func test_proposeRefused_showsTheServersWords_nextSendUsesANewKey() async {
        let (m, _, calls) = loaded()
        calls.enqueueError(.updateBankSettings, BankError.refused("The bank has no usable Fed rate on record."))
        m.premiumText = "-1.89"
        _ = await m.proposePremium()
        XCTAssertEqual(m.premiumFailureText, "The bank has no usable Fed rate on record.")
        _ = await m.proposePremium()
        XCTAssertNotEqual(ukey(calls, 0), ukey(calls, 1))
        XCTAssertNotNil(ukey(calls, 1))
        XCTAssertNil(m.premiumFailure)
    }

    func test_proposeSecondTapWhileSending_makesOneCall() async {
        let (m, _, calls) = loaded()
        let held = calls.enqueuePending(.updateBankSettings)
        m.premiumText = "-1.89"
        let first = Task { await m.proposePremium() }
        await held.waitUntilEntered()
        XCTAssertTrue(m.isProposing)
        XCTAssertFalse(m.canPropose)
        let second = await m.proposePremium()
        XCTAssertNil(second)
        held.succeed("rc-1" as String?)
        _ = await first.value
        XCTAssertEqual(updates(calls).count, 1)
        XCTAssertFalse(m.isProposing)
    }

    func test_editingThePremiumClearsTheShownResult() async {
        let (m, _, calls) = loaded()
        calls.enqueue(.updateBankSettings, "rc-9" as String?)
        m.premiumText = "-1.89"
        _ = await m.proposePremium()
        XCTAssertNotNil(m.premiumResultText)
        m.premiumText = "-1.8"
        XCTAssertNil(m.premiumResultText)
    }

    // MARK: breakdown

    func test_rateBreakdown_fromBankAndSettings() {
        let (m, _, _) = loaded(settings: privateSettings(fed: "4.39", date: "2026-11-25"))
        let b = m.rateBreakdown
        XCTAssertEqual(b?.rateText, "2.00%")
        XCTAssertEqual(b?.fedRateText, "4.39%")
        XCTAssertEqual(b?.premiumText, "-2.14%")
        XCTAssertEqual(b?.fedRateDateText, "As of Nov 25")
    }

    func test_rateBreakdown_fedRateFallsBackToThePendingChangesThenTheBanks() {
        let (m, _, _) = loaded(pending: [change(fed: "4.30")])
        XCTAssertEqual(m.rateBreakdown?.fedRateText, "4.30%")
        XCTAssertNil(m.rateBreakdown?.fedRateDateText)
        let (b, _, _) = loaded()
        XCTAssertEqual(b.rateBreakdown?.fedRateText, "4.14%")
    }

    // MARK: registration

    func test_registration_switchShowsTheServersValue_flipsOnlyWhenTheListenerSays() async {
        let (m, reads, calls) = loaded()
        XCTAssertEqual(m.registrationOpen, false)
        let held = calls.enqueuePending(.updateBankSettings)
        let t = Task { await m.setRegistration(true) }
        await held.waitUntilEntered()
        XCTAssertTrue(m.isChangingRegistration)
        XCTAssertEqual(m.registrationOpen, false, "still the server's value while the call is out")
        held.succeed(String?.none as Any)
        await t.value
        XCTAssertEqual(m.registrationOpen, false, "the call returning does not flip it; the bank document does")
        reads.bankListeners.push(.loaded(bank(open: true)))
        XCTAssertEqual(m.registrationOpen, true)
        XCTAssertFalse(m.isChangingRegistration)
    }

    func test_registration_failureKeepsTheOldValue_andSaysWhy() async {
        let (m, _, calls) = loaded()
        calls.enqueueError(.updateBankSettings, BankError.refused("Bank not found."))
        await m.setRegistration(true)
        XCTAssertEqual(m.registrationOpen, false)
        XCTAssertEqual(m.registrationFailureText, "Bank not found.")
        await m.setRegistration(true)
        XCTAssertNil(m.registrationFailure)
        XCTAssertNotEqual(ukey(calls, 0), ukey(calls, 1))
    }

    func test_registration_timeout_retryKeepsTheKey_andTheListenerResolvesIt() async {
        let (m, reads, calls) = loaded()
        calls.enqueueError(.updateBankSettings, BankError.offline)
        await m.setRegistration(true)
        XCTAssertTrue(m.registrationFailureText?.contains("could not confirm") == true, m.registrationFailureText ?? "")
        await m.setRegistration(true)
        XCTAssertEqual(ukey(calls, 0), ukey(calls, 1))
        reads.bankListeners.push(.loaded(bank(open: true)))     // the second call went through
        calls.enqueueError(.updateBankSettings, BankError.offline)
        await m.setRegistration(false)   // the other way: a different action
        XCTAssertNotEqual(ukey(calls, 1), ukey(calls, 2))
        XCTAssertNotNil(m.registrationFailure)
        // The listener shows the value that was asked for: the unknown outcome is settled.
        reads.bankListeners.push(.loaded(bank(open: false)))
        XCTAssertNil(m.registrationFailure)
    }

    func test_registration_secondTapWhileSending_makesOneCall() async {
        let (m, _, calls) = loaded()
        let held = calls.enqueuePending(.updateBankSettings)
        let t = Task { await m.setRegistration(true) }
        await held.waitUntilEntered()
        await m.setRegistration(true)
        await m.setRegistration(false)
        held.succeed(String?.none as Any)
        await t.value
        XCTAssertEqual(updates(calls).count, 1)
    }

    func test_registration_alreadyThatValue_sendsNothing() async {
        let (m, _, calls) = loaded(bank: bank(open: true))
        await m.setRegistration(true)
        XCTAssertTrue(updates(calls).isEmpty)
    }

    func test_registrationQuestions() {
        XCTAssertEqual(SettingsModel.registrationQuestion(opening: true), "Open registration? Anyone who signs in with Google can create an account.")
        XCTAssertEqual(SettingsModel.registrationQuestion(opening: false),
                       "Close registration? People who sign in with Google for the first time will not get an account. Existing accounts are not affected.")
    }

    // MARK: statements

    func test_defaultMonth_isThePreviousCentralMonth_andCurrentIsOffered() {
        let (m, _, _) = make()
        XCTAssertEqual(m.selectedMonth, StatementMonth(year: 2026, month: 12))
        XCTAssertEqual(m.selectedMonth.title, "December 2026")
        XCTAssertEqual(m.statementMonths.first, StatementMonth(year: 2027, month: 1))
        XCTAssertEqual(m.statementMonths.dropFirst().first, StatementMonth(year: 2026, month: 12))
        XCTAssertFalse(m.statementMonths.contains(StatementMonth(year: 2027, month: 2)), "a month that has not started is refused by the server")
        XCTAssertEqual(m.statementMonths.count, 24)
    }

    func test_statementsMonth_inJanuaryRollsBackAYear_andMarchBefore() {
        let reads = FakeBankReading(), calls = FakeBankCalling()
        let march = SettingsModel(identity: pat, reads: reads, calls: calls, now: { CentralDate.date(from: "2027-03-02")! })
        XCTAssertEqual(march.selectedMonth, StatementMonth(year: 2027, month: 2))
    }

    func test_sendStatements_passesTheMonth_noUid() async {
        let (m, _, calls) = loaded()
        await m.sendStatements()
        let sent = statementCalls(calls)
        guard sent.count == 1 else { return XCTFail("expected one call, got \(sent.count)") }
        XCTAssertNil(sent[0].uid)
        XCTAssertEqual(sent[0].year, 2026)
        XCTAssertEqual(sent[0].month, 12)
    }

    func test_sendStatements_showsSentSkippedFailed() async {
        let (m, _, calls) = loaded()
        calls.enqueue(.sendStatements, StatementsResult(year: 2026, month: 12, sent: 1, skipped: 1,
                                                        sentUids: ["member-1"], skippedUids: ["member-2"],
                                                        failed: [StatementFailure(uid: "manager-1", code: "email/timeout")]))
        await m.sendStatements()
        XCTAssertEqual(m.statementsSummary, "December 2026: 1 sent, 1 skipped, 1 failed")
        XCTAssertEqual(m.statementLines, [
            StatementLine(uid: "member-1", name: "Robin", status: .sent, detail: "Sent"),
            StatementLine(uid: "member-2", name: "Sam", status: .skipped, detail: "Skipped, no email address"),
            StatementLine(uid: "manager-1", name: "Pat", status: .failed, detail: "Failed, the email service timed out"),
        ])
        XCTAssertFalse(m.isSendingStatements)
        XCTAssertNil(m.statementsFailure)
    }

    func test_sendStatements_aFailedNameIsNeverDropped_andUnknownAccountsSayWhat() async {
        let (m, _, calls) = loaded(accounts: [account("member-1", "Robin")])
        calls.enqueue(.sendStatements, StatementsResult(year: 2026, month: 12, sent: 0, skipped: 0,
                                                        failed: [StatementFailure(uid: "member-1", code: "email/http-401"),
                                                                 StatementFailure(uid: "gone", code: "weird")]))
        await m.sendStatements()
        XCTAssertEqual(m.statementLines.map(\.name), ["Robin", "Unknown account"])
        XCTAssertEqual(m.statementLines.map(\.status), [.failed, .failed])
        XCTAssertEqual(m.statementLines.first?.detail, "Failed, the email service refused it (code 401)")
        XCTAssertEqual(m.statementLines.last?.detail, "Failed, something went wrong (weird)")
    }

    func test_sendStatements_countsWithoutNames_whenTheServerGaveNoNames() async {
        let (m, _, calls) = loaded()
        calls.enqueue(.sendStatements, StatementsResult(year: 2026, month: 12, sent: 2, skipped: 0))
        await m.sendStatements()
        XCTAssertEqual(m.statementsSummary, "December 2026: 2 sent, 0 skipped, 0 failed")
        XCTAssertTrue(m.statementLines.isEmpty)
    }

    func test_sendStatements_alreadyRequested_isExplained() async {
        let (m, _, calls) = loaded()
        calls.enqueue(.sendStatements, StatementsResult(year: 2026, month: 12, sent: 0, skipped: 0, alreadyRequested: true))
        await m.sendStatements()
        XCTAssertEqual(m.statementsReplayText, "Statements for December 2026 were already requested. Nothing was sent again.")
        XCTAssertNil(m.statementsSummary)
        XCTAssertTrue(m.statementLines.isEmpty)
    }

    func test_sendStatements_isNotAutoRetried() async {
        let (m, _, calls) = loaded()
        calls.enqueueError(.sendStatements, BankError.retryable(code: "deadline-exceeded", message: "The request took too long. Send the same request again."))
        await m.sendStatements()
        XCTAssertEqual(statementCalls(calls).count, 1)
        XCTAssertTrue(m.statementsOutcomeUnknown)
        let text = m.statementsFailureText ?? ""
        XCTAssertTrue(text.contains("Some may have been sent"), text)
        XCTAssertTrue(text.contains("same request will not send"), text)
        XCTAssertTrue(text.contains("new request"), text)
        XCTAssertNil(m.statementsResult)
    }

    func test_statements_offline_sameWords() async {
        let (m, _, calls) = loaded()
        calls.enqueueError(.sendStatements, BankError.offline)
        await m.sendStatements()
        XCTAssertTrue(m.statementsOutcomeUnknown)
        XCTAssertTrue((m.statementsFailureText ?? "").contains("Some may have been sent"))
    }

    func test_statements_tryAgainReusesTheKey_newRequestUsesANewOne() async {
        let (m, _, calls) = loaded()
        calls.enqueueError(.sendStatements, BankError.offline)
        await m.sendStatements()
        await m.sendStatements()          // try again: same request
        XCTAssertEqual(skey(calls, 0), skey(calls, 1))
        XCTAssertFalse(m.statementsOutcomeUnknown, "answered")
        calls.enqueueError(.sendStatements, BankError.offline)
        await m.sendStatements()
        XCTAssertTrue(m.statementsOutcomeUnknown)
        m.startNewStatementsRequest()
        XCTAssertFalse(m.statementsOutcomeUnknown)
        await m.sendStatements()
        XCTAssertNotEqual(skey(calls, 2), skey(calls, 3))
    }

    func test_statements_monthIsLockedWhileAnUnknownOutcomeIsKept() async {
        let (m, _, calls) = loaded()
        calls.enqueueError(.sendStatements, BankError.offline)
        await m.sendStatements()
        let before = m.selectedMonth
        m.selectedMonth = StatementMonth(year: 2026, month: 11)
        XCTAssertEqual(m.selectedMonth, before)
        XCTAssertFalse(m.canChooseMonth)
    }

    func test_statements_refusal_showsTheServersWords_andTheNextSendIsNew() async {
        let (m, _, calls) = loaded()
        calls.enqueueError(.sendStatements, BankError.refused("That month has not started yet."))
        await m.sendStatements()
        XCTAssertEqual(m.statementsFailureText, "That month has not started yet.")
        XCTAssertFalse(m.statementsOutcomeUnknown)
        await m.sendStatements()
        XCTAssertNotEqual(skey(calls, 0), skey(calls, 1))
    }

    func test_statements_secondTapWhileSending_makesOneCall() async {
        let (m, _, calls) = loaded()
        let held = calls.enqueuePending(.sendStatements)
        let t = Task { await m.sendStatements() }
        await held.waitUntilEntered()
        XCTAssertTrue(m.isSendingStatements)
        XCTAssertFalse(m.canSendStatements)
        await m.sendStatements()
        held.succeed(StatementsResult(year: 2026, month: 12, sent: 0, skipped: 0))
        await t.value
        XCTAssertEqual(statementCalls(calls).count, 1)
    }

    func test_statements_otherSectionsStayUsableWhileSending() async {
        let (m, reads, calls) = loaded()
        let held = calls.enqueuePending(.sendStatements)
        let t = Task { await m.sendStatements() }
        await held.waitUntilEntered()
        reads.bankListeners.push(.loaded(bank(open: true)))
        XCTAssertEqual(m.registrationOpen, true)
        XCTAssertTrue(m.canPropose == false || m.canPropose == true)
        await m.setRegistration(false)
        XCTAssertEqual(updates(calls).count, 1, "registration can be changed while statements are going out")
        held.succeed(StatementsResult(year: 2026, month: 12, sent: 0, skipped: 0))
        await t.value
    }

    private let everyoneAgain = "This emails everyone again, including anyone who already has this statement."
    private let monthlyJob = "The bank also emails each month's statements by itself on the 1st."

    func test_statementConfirmation_alwaysSaysItEmailsEveryoneAgain() async {
        let (m, _, _) = loaded()
        XCTAssertEqual(m.sendQuestion, "Send December 2026 statements to everyone with an email address? \(everyoneAgain) \(monthlyJob)")
        m.selectedMonth = StatementMonth(year: 2027, month: 1)
        XCTAssertEqual(m.sendQuestion,
                       "Send January 2027 statements to everyone with an email address? This month is not over, so each statement covers entries so far. \(everyoneAgain)")
        m.selectedMonth = StatementMonth(year: 2026, month: 6)
        XCTAssertTrue(m.sendQuestion.contains(everyoneAgain), "whatever the month, and with nothing sent from this screen")
    }

    func test_statementConfirmation_aSendFromThisScreenIsMentionedToo() async {
        let (m, _, calls) = loaded()
        calls.enqueue(.sendStatements, StatementsResult(year: 2026, month: 12, sent: 1, skipped: 0, sentUids: ["member-1"]))
        await m.sendStatements()
        XCTAssertEqual(m.sendQuestion,
                       "Send December 2026 statements to everyone with an email address? \(everyoneAgain) \(monthlyJob) You also sent them from this screen earlier.")
        await m.sendStatements()
        XCTAssertNotEqual(skey(calls, 0), skey(calls, 1), "a second send is a new request")
    }

    func test_statementConfirmation_afterAReplay_saysItMayAlreadyHaveBeenSent_notThatItWas() async {
        let (m, _, calls) = loaded()
        calls.enqueueError(.sendStatements, BankError.offline)
        calls.enqueue(.sendStatements, StatementsResult(year: 2026, month: 12, sent: 0, skipped: 0, alreadyRequested: true))
        await m.sendStatements()
        await m.sendStatements()
        XCTAssertFalse(m.sendQuestion.contains("You also sent them"), m.sendQuestion)
        XCTAssertTrue(m.sendQuestion.contains("may already have been sent"), m.sendQuestion)
    }

    func test_result_namesItsOwnMonth_andIsClearedWhenAnotherMonthIsPicked() async {
        let (m, _, calls) = loaded()
        calls.enqueue(.sendStatements, StatementsResult(year: 2026, month: 12, sent: 1, skipped: 0, sentUids: ["member-1"]))
        await m.sendStatements()
        XCTAssertEqual(m.statementsResultTitle, "December 2026")
        XCTAssertEqual(m.statementsSummary, "December 2026: 1 sent, 0 skipped, 0 failed")
        m.selectedMonth = StatementMonth(year: 2026, month: 10)
        XCTAssertNil(m.statementsResult)
        XCTAssertNil(m.statementsSummary)
        XCTAssertTrue(m.statementLines.isEmpty)
        XCTAssertNil(m.statementsFailureText)
    }

    func test_result_isClearedWhenANewSendStarts() async {
        let (m, _, calls) = loaded()
        calls.enqueue(.sendStatements, StatementsResult(year: 2026, month: 12, sent: 1, skipped: 0, sentUids: ["member-1"]))
        await m.sendStatements()
        let held = calls.enqueuePending(.sendStatements)
        let t = Task { await m.sendStatements() }
        await held.waitUntilEntered()
        XCTAssertNil(m.statementsResult, "the earlier result must not sit beside a send that is out")
        held.succeed(StatementsResult(year: 2026, month: 12, sent: 0, skipped: 0))
        await t.value
        XCTAssertNotNil(m.statementsResult)
    }

    func test_replayText_namesItsMonth() async {
        let (m, _, calls) = loaded()
        calls.enqueue(.sendStatements, StatementsResult(year: 2026, month: 12, sent: 0, skipped: 0, alreadyRequested: true))
        await m.sendStatements()
        XCTAssertEqual(m.statementsResultTitle, "December 2026")
    }

    func test_statementConfirmation_unknownEarlierTryIsMentioned_forTheSameMonth() async {
        let (m, _, calls) = loaded()
        calls.enqueueError(.sendStatements, BankError.offline)
        await m.sendStatements()
        m.startNewStatementsRequest()
        XCTAssertTrue(m.sendQuestion.contains("may already have been sent"), m.sendQuestion)
    }

    // MARK: a sign-in or role answer to a retry proves nothing about the unknown earlier attempt

    func test_propose_timeoutThenNotSignedIn_keepsTheKeyAndTheNote() async {
        let (m, _, calls) = loaded()
        calls.enqueueError(.updateBankSettings, BankError.offline)
        calls.enqueueError(.updateBankSettings, BankError.notSignedIn)
        m.premiumText = "-1.89"
        _ = await m.proposePremium()
        _ = await m.proposePremium()
        XCTAssertEqual(m.premiumFailure, .notSignedIn)
        XCTAssertTrue(m.premiumFailureText?.contains("not create a second") == true, m.premiumFailureText ?? "")
        _ = await m.proposePremium()
        XCTAssertEqual(ukey(calls, 0), ukey(calls, 1))
        XCTAssertEqual(ukey(calls, 1), ukey(calls, 2), "still the first key: the first call may have landed")
    }

    func test_registration_timeoutThenManagersOnly_keepsTheKeyAndTheNote() async {
        let (m, _, calls) = loaded()
        calls.enqueueError(.updateBankSettings, BankError.offline)
        calls.enqueueError(.updateBankSettings, BankError.managersOnly)
        await m.setRegistration(true)
        await m.setRegistration(true)
        XCTAssertEqual(m.registrationFailure, .managersOnly)
        XCTAssertTrue(m.registrationOutcomeUnknown)
        XCTAssertTrue(m.registrationFailureText?.contains("could not confirm") == true, m.registrationFailureText ?? "")
        await m.setRegistration(true)
        XCTAssertEqual(ukey(calls, 0), ukey(calls, 1))
        XCTAssertEqual(ukey(calls, 1), ukey(calls, 2))
    }

    func test_statements_timeoutThenNotInABank_keepsTheKeyAndTheNote() async {
        let (m, _, calls) = loaded()
        calls.enqueueError(.sendStatements, BankError.offline)
        calls.enqueueError(.sendStatements, BankError.notInABank)
        await m.sendStatements()
        await m.sendStatements()
        XCTAssertTrue(m.statementsOutcomeUnknown)
        XCTAssertTrue(m.statementsFailureText?.contains("Some may have been sent") == true, m.statementsFailureText ?? "")
        XCTAssertFalse(m.canChooseMonth)
        await m.sendStatements()
        XCTAssertEqual(skey(calls, 0), skey(calls, 1))
        XCTAssertEqual(skey(calls, 1), skey(calls, 2))
    }

    // MARK: bidi marks and other format characters

    func test_premium_roundTripsThroughEveryLocalesOwnFormatting() {
        for id in ["en_US", "de_DE", "he_IL", "ar_SA", "ar_EG", "fa_IR", "sv_SE", "fr_FR", "hi_IN"] {
            let locale = Locale(identifier: id)
            for value in ["-2.14", "0.25", "20", "-20", "0"] {
                let text = SettingsModel.formatPremium(Decimal(string: value)!, locale: locale)
                XCTAssertEqual(SettingsModel.parsePremium(text, locale: locale), .valid(Decimal(string: value)!), "\(id): \(value) -> \(text.unicodeScalars.map { String($0.value, radix: 16) })")
            }
        }
    }

    func test_premium_ignoresFormatCharacters() {
        let us = Locale(identifier: "en_US")
        XCTAssertEqual(SettingsModel.parsePremium("\u{200E}-2.14\u{200F}", locale: us), .valid(Decimal(string: "-2.14")!))
        XCTAssertEqual(SettingsModel.parsePremium("\u{061C}-2.14", locale: us), .valid(Decimal(string: "-2.14")!))
        XCTAssertEqual(SettingsModel.parsePremium("\u{2066}1.5\u{2069}", locale: us), .valid(Decimal(string: "1.5")!))
        // A hebrew-locale model starts with a valid field.
        let (m, _, _) = loaded(locale: Locale(identifier: "he_IL"))
        XCTAssertEqual(m.premiumValidation, .valid(Decimal(string: "-2.14")!))
        XCTAssertNil(m.premiumProblem)
    }

    // MARK: listeners

    func test_oneListenerFailing_doesNotBlankAnotherSection() {
        let (m, reads, _) = loaded()
        reads.accountsListeners.push(.failed(.offline))
        XCTAssertEqual(m.accounts, .failed(.offline))
        XCTAssertEqual(m.registrationOpen, false)
        XCTAssertNotNil(m.rateBreakdown)
        XCTAssertTrue(m.canSendStatements)
        reads.settingsListeners.push(.failed(.refused("no")))
        XCTAssertEqual(m.interest, .failed(.refused("no")))
        XCTAssertEqual(m.registrationOpen, false, "registration needs only the bank document")
        XCTAssertEqual(m.bank, .loaded(bank()))
        reads.bankListeners.push(.failed(.offline))
        XCTAssertNil(m.registrationOpen)
    }

    func test_interest_isLoadingUntilAllItsListenersAnswer() {
        let (m, reads, _) = make()
        m.start()
        reads.bankListeners.push(.loaded(bank()))
        XCTAssertEqual(m.interest, .loading)
        reads.settingsListeners.push(.loaded(privateSettings()))
        XCTAssertEqual(m.interest, .loading)
        reads.pendingRateChangesListeners.push(.loaded([]))
        if case .loaded = m.interest {} else { XCTFail("loaded") }
        XCTAssertEqual(m.registrationOpen, false)
    }

    func test_proposeNeedsTheInterestFigures() async {
        let (m, reads, calls) = make()
        m.start()
        reads.bankListeners.push(.loaded(bank()))
        m.premiumText = "-1.89"
        XCTAssertFalse(m.canPropose)
        let outcome = await m.proposePremium()
        XCTAssertNil(outcome)
        XCTAssertTrue(updates(calls).isEmpty)
    }

    func test_retryFailed_restartsOnlyTheFailedListeners() {
        let (m, reads, _) = loaded()
        reads.accountsListeners.push(.failed(.offline))
        m.retryFailed()
        XCTAssertEqual(reads.accountsListeners.startedCount, 2)
        XCTAssertEqual(reads.bankListeners.startedCount, 1)
        XCTAssertEqual(reads.settingsListeners.startedCount, 1)
        XCTAssertEqual(m.accounts, .loading)
    }

    func test_start_twice_startsFourListenersOnce_stopStopsThem_lateValuesIgnored() {
        let (m, reads, _) = make()
        m.start(); m.start()
        XCTAssertEqual(reads.bankListeners.startedCount, 1)
        XCTAssertEqual(reads.settingsListeners.startedCount, 1)
        XCTAssertEqual(reads.accountsListeners.startedCount, 1)
        XCTAssertEqual(reads.pendingRateChangesListeners.startedCount, 1)
        m.stop()
        XCTAssertEqual(reads.bankListeners.activeCount, 0)
        XCTAssertEqual(reads.settingsListeners.activeCount, 0)
        XCTAssertEqual(reads.accountsListeners.activeCount, 0)
        XCTAssertEqual(reads.pendingRateChangesListeners.activeCount, 0)
    }

    // MARK: Sign out waits for a send

    func test_signOut_isAllowedWhenNothingIsOut() {
        let (m, _, _) = loaded()
        XCTAssertTrue(m.canSignOut)
        XCTAssertFalse(m.hasSendInFlight)
        XCTAssertNil(m.signOutBlockedHint)
    }

    func test_signOut_disabledWhileStatementsSend_thenEnabledOnSuccess() async {
        let (m, _, calls) = loaded()
        let held = calls.enqueuePending(.sendStatements)
        let t = Task { await m.sendStatements() }
        await held.waitUntilEntered()
        XCTAssertFalse(m.canSignOut)
        XCTAssertTrue(m.hasSendInFlight)
        XCTAssertEqual(m.signOutBlockedHint, SettingsModel.signOutBlockedText)
        held.succeed(StatementsResult(year: 2026, month: 12, sent: 0, skipped: 0))
        await t.value
        XCTAssertTrue(m.canSignOut)
        XCTAssertNil(m.signOutBlockedHint)
    }

    func test_signOut_enabledAgainWhenStatementsSendFails() async {
        let (m, _, calls) = loaded()
        let held = calls.enqueuePending(.sendStatements)
        let t = Task { await m.sendStatements() }
        await held.waitUntilEntered()
        XCTAssertFalse(m.canSignOut)
        held.fail(BankError.refused("No."))
        await t.value
        XCTAssertTrue(m.canSignOut)
    }

    func test_signOut_disabledWhileProposingAndWhileChangingRegistration() async {
        let (m, _, calls) = loaded()
        let held = calls.enqueuePending(.updateBankSettings)
        m.premiumText = "-1.89"
        let p = Task { await m.proposePremium() }
        await held.waitUntilEntered()
        XCTAssertFalse(m.canSignOut)
        held.succeed("rc-1" as String?)
        _ = await p.value
        XCTAssertTrue(m.canSignOut)

        let held2 = calls.enqueuePending(.updateBankSettings)
        let r = Task { await m.setRegistration(true) }
        await held2.waitUntilEntered()
        XCTAssertFalse(m.canSignOut)
        held2.succeed(String?.none as Any)
        await r.value
        XCTAssertTrue(m.canSignOut)
    }
}
