import Foundation

public protocol BankCalling: Sendable {
    /// `signIn` is true only right after the person completed the Google sign-in sheet in this run.
    func createAccount(signIn: Bool) async throws -> (bankId: String, created: Bool)
    /// The check-in at app launch for a person who is already signed in: `createAccount(signIn: false)` with a short limit
    /// (`Session.launchCheckInTimeout`), so a slow server cannot hold the launch screen for a minute. Nothing else uses the limit.
    func launchCheckIn() async throws -> (bankId: String, created: Bool)
    func createWithdrawalRequest(key: OperationKey, amount: Cents, description: String) async throws -> String
    func cancelWithdrawalRequest(key: OperationKey, requestId: String) async throws
    /// returns the transferId
    func approveWithdrawalRequest(key: OperationKey, requestId: String) async throws -> String
    func rejectWithdrawalRequest(key: OperationKey, requestId: String, reason: String?) async throws
    /// Puts a decided request back to waiting (managers). `reason` is required.
    func reopenWithdrawalRequest(key: OperationKey, requestId: String, reason: String) async throws
    /// Cancels a decided request, reversing its entry if it was approved (managers). `reason` is required.
    func cancelDecidedWithdrawalRequest(key: OperationKey, requestId: String, reason: String) async throws
    /// returns the balance after
    func adminCreateTransaction(key: OperationKey, uid: String, type: EntryType, amount: Cents, description: String?, businessDate: String?) async throws -> Cents
    /// returns negativeUids
    func reverseTransaction(key: OperationKey, transferId: String, reason: String) async throws -> [String]
    func approveRateChange(key: OperationKey, rateChangeId: String) async throws
    func rejectRateChange(key: OperationKey, rateChangeId: String) async throws
    /// returns the rateChangeId, if a proposal was made. Send the premium as a JSON number built from the Decimal, never a Double.
    func updateBankSettings(key: OperationKey, premiumPercent: Decimal?, allowNewUsers: Bool?) async throws -> String?
    func sendStatements(key: OperationKey, uid: String?, year: Int?, month: Int?) async throws -> StatementsResult
    func setupAdmin(key: OperationKey, uid: String) async throws
    /// Turns interest on or off for one account (managers). The house account is refused.
    func setInterestBearing(key: OperationKey, uid: String, interestBearing: Bool) async throws
}

extension BankCalling {
    /// Without a transport of its own (fakes, previews) the launch check-in is the ordinary one.
    public func launchCheckIn() async throws -> (bankId: String, created: Bool) { try await createAccount(signIn: false) }
}
