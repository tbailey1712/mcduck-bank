import XCTest
@testable import BankCore

final class BankErrorTests: XCTestCase {
    func test_registrationClosed() {
        XCTAssertEqual(BankError.from(code: "failed-precondition", message: "New accounts are not being accepted right now."), .registrationClosed)
    }
    func test_managersOnly() {
        XCTAssertEqual(BankError.from(code: "permission-denied", message: "Only a manager can do this."), .managersOnly)
    }
    func test_notInABank() {
        XCTAssertEqual(BankError.from(code: "permission-denied", message: "This account does not belong to a bank."), .notInABank)
    }
    func test_unauthenticated() {
        XCTAssertEqual(BankError.from(code: "unauthenticated", message: "Sign in first."), .notSignedIn)
    }
    func test_abortedIsRetryableAndRemembersCode() {
        let e = BankError.from(code: "aborted", message: "The bank was busy. Send the same request again.")
        XCTAssertEqual(e, .retryable(code: "aborted", message: "The bank was busy. Send the same request again."))
        XCTAssertTrue(e.isRetryable)
        XCTAssertEqual(e.message, "The bank was busy. Send the same request again.")
        for c in ["unavailable", "deadline-exceeded", "internal"] {
            XCTAssertEqual(BankError.from(code: c, message: "m"), .retryable(code: c, message: "m"))
        }
    }
    func test_refusedKeepsMessage() {
        let e = BankError.from(code: "failed-precondition", message: "Not enough available balance.")
        XCTAssertEqual(e, .refused("Not enough available balance."))
        XCTAssertFalse(e.isRetryable)
        XCTAssertEqual(e.message, "Not enough available balance.")
        for c in ["not-found", "invalid-argument", "permission-denied"] {
            XCTAssertEqual(BankError.from(code: c, message: "x"), .refused("x"))
        }
    }
    func test_keyReused() {
        XCTAssertEqual(BankError.from(code: "already-exists", message: "This request key was already used for a different request."), .keyReused)
        XCTAssertEqual(BankError.from(code: "already-exists", message: "This request key was already used."), .refused("This request key was already used."))
    }
    func test_unknownCodeIsRetryable_notRefused() {
        for c in ["data-loss", "cancelled", "unknown", "resource-exhausted", "unimplemented", "something-new"] {
            XCTAssertEqual(BankError.from(code: c, message: "x"), .retryable(code: c, message: "x"), c)
        }
        for c in ["invalid-argument", "not-found", "already-exists", "permission-denied", "failed-precondition", "out-of-range"] {
            XCTAssertEqual(BankError.from(code: c, message: "x"), .refused("x"), c)
        }
        XCTAssertFalse(BankError.offline.message.isEmpty)
    }
    func test_emptyServerMessageGetsAGenericSentence() {
        XCTAssertFalse(BankError.from(code: "unknown", message: "").message.isEmpty)
    }

    func test_saysNothingAboutEarlierAttempt_onlyForSignInAndRoleAnswers() {
        // The server checks sign-in and role before it looks at the key (contract 2.1), so these say nothing about a
        // first attempt whose outcome was unknown.
        for e in [BankError.notSignedIn, .notInABank, .managersOnly] { XCTAssertTrue(e.saysNothingAboutEarlierAttempt, "\(e)") }
        let retryable = BankError.retryable(code: "internal", message: "x")
        for e in [BankError.refused("x"), .keyReused, .offline, .registrationClosed, retryable] {
            XCTAssertFalse(e.saysNothingAboutEarlierAttempt, "\(e)")
        }
    }
}
