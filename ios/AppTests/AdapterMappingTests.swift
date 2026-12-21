import XCTest
import FirebaseFunctions
import FirebaseFirestore
import BankCore
@testable import McDuckBank

/// Pure decisions of the Firebase adapters; no emulators needed.
final class AdapterMappingTests: XCTestCase {
    private let allCodes: [FunctionsErrorCode] = [
        .OK, .cancelled, .unknown, .invalidArgument, .deadlineExceeded, .notFound, .alreadyExists, .permissionDenied,
        .resourceExhausted, .failedPrecondition, .aborted, .outOfRange, .unimplemented, .internal, .unavailable,
        .dataLoss, .unauthenticated,
    ]

    func test_documentState() {
        XCTAssertEqual(FirebaseBankReads.documentState(exists: true, fromCache: false), .present)
        XCTAssertEqual(FirebaseBankReads.documentState(exists: true, fromCache: true), .present)
        XCTAssertEqual(FirebaseBankReads.documentState(exists: false, fromCache: false), .missing)
        XCTAssertEqual(FirebaseBankReads.documentState(exists: false, fromCache: true), .offline)
    }

    func test_queryState() {
        // Offline with nothing cached: an empty answer from the cache is "no connection", never "an empty list".
        XCTAssertEqual(FirebaseBankReads.queryState(isEmpty: true, fromCache: true), .offline)
        // The server's later (or first) answer replaces it, so a genuinely empty list is shown once the server confirms.
        XCTAssertEqual(FirebaseBankReads.queryState(isEmpty: true, fromCache: false), .present)
        // Cached rows are shown, as for a document.
        XCTAssertEqual(FirebaseBankReads.queryState(isEmpty: false, fromCache: true), .present)
        XCTAssertEqual(FirebaseBankReads.queryState(isEmpty: false, fromCache: false), .present)
    }

    func test_firestoreErrors() {
        func code(_ c: FirestoreErrorCode.Code) -> BankError { FirebaseBankReads.bankError(domain: FirestoreErrorDomain, code: c.rawValue) }
        XCTAssertEqual(code(.permissionDenied), .refused("You do not have access to this."))
        XCTAssertEqual(code(.unavailable), .offline)
        XCTAssertEqual(code(.unauthenticated), .notSignedIn)
        XCTAssertTrue(code(.deadlineExceeded).isRetryable)
        XCTAssertEqual(code(.failedPrecondition), .refused("This could not be loaded."))
        XCTAssertTrue(FirebaseBankReads.bankError(domain: "other", code: 1).isRetryable)
    }

    func test_sdkDefaultTextIsReplacedForEveryCode() {
        for code in allCodes {
            let name = FirebaseBankCalls.codeString(code)
            let sdkDefault = name.replacingOccurrences(of: "-", with: " ").uppercased()
            for text in [sdkDefault, ""] {
                let error = FirebaseBankCalls.bankError(code: name, sdkMessage: text)
                XCTAssertFalse(error.message.isEmpty, name)
                XCTAssertNotEqual(error.message, sdkDefault, name)
                XCTAssertNotEqual(error.message, name, name)
            }
        }
        XCTAssertEqual(FirebaseBankCalls.bankError(code: "deadline-exceeded", sdkMessage: "DEADLINE EXCEEDED"),
                       .retryable(code: "deadline-exceeded", message: "The request took too long. Send the same request again."))
        XCTAssertEqual(FirebaseBankCalls.bankError(code: "unavailable", sdkMessage: "UNAVAILABLE"),
                       .retryable(code: "unavailable", message: "The service is unavailable. Send the same request again."))
        XCTAssertEqual(FirebaseBankCalls.bankError(code: "internal", sdkMessage: "INTERNAL"),
                       .retryable(code: "internal", message: "The server could not complete this request."))
        XCTAssertEqual(FirebaseBankCalls.bankError(code: "resource-exhausted", sdkMessage: "RESOURCE EXHAUSTED"),
                       .retryable(code: "resource-exhausted", message: "The server could not complete this request."))
        XCTAssertEqual(FirebaseBankCalls.bankError(code: "data-loss", sdkMessage: "DATA LOSS"),
                       .retryable(code: "data-loss", message: "The server could not complete this request."))
    }

    func test_serverSentencesPassThroughUnchanged() {
        XCTAssertEqual(FirebaseBankCalls.bankError(code: "failed-precondition", sdkMessage: "Not enough available balance."),
                       .refused("Not enough available balance."))
        XCTAssertEqual(FirebaseBankCalls.bankError(code: "failed-precondition", sdkMessage: "New accounts are not being accepted right now."),
                       .registrationClosed)
        XCTAssertEqual(FirebaseBankCalls.bankError(code: "permission-denied", sdkMessage: "Only a manager can do this."), .managersOnly)
        XCTAssertEqual(FirebaseBankCalls.bankError(code: "aborted", sdkMessage: "The bank was busy. Send the same request again."),
                       .retryable(code: "aborted", message: "The bank was busy. Send the same request again."))
    }

    func test_malformedReplyIsRetryableInternal() {
        let expected = BankError.retryable(code: "internal", message: "The server could not complete this request.")
        XCTAssertEqual(FirebaseBankCalls.bankError(code: "internal", sdkMessage: "Response was not a dictionary."), expected)
        XCTAssertEqual(FirebaseBankCalls.bankError(code: "unknown", sdkMessage: "Response is missing data field."), expected)
    }

    func test_offlineURLErrors() {
        let e = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        XCTAssertEqual(FirebaseBankCalls.map(e), .offline)
        let wrapped = NSError(domain: FunctionsErrorDomain, code: FunctionsErrorCode.unavailable.rawValue,
                              userInfo: [NSUnderlyingErrorKey: e, NSLocalizedDescriptionKey: "UNAVAILABLE"])
        XCTAssertEqual(FirebaseBankCalls.map(wrapped), .offline)
    }
}
