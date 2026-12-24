import XCTest
import FirebaseFunctions
import FirebaseAuth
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

    func test_undoAndCancelCallablesSendKeyRequestIdAndReason() {
        let data = FirebaseBankCalls.decidedRequestPayload(key: OperationKey(value: "key-1"), requestId: "request-1", reason: "Wrong amount")
        XCTAssertEqual(Set(data.keys), ["key", "requestId", "reason"])
        XCTAssertEqual(data["key"] as? String, "key-1")
        XCTAssertEqual(data["requestId"] as? String, "request-1")
        XCTAssertEqual(data["reason"] as? String, "Wrong amount")
    }

    func test_offlineURLErrors() {
        let e = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        XCTAssertEqual(FirebaseBankCalls.map(e), .offline)
        let wrapped = NSError(domain: FunctionsErrorDomain, code: FunctionsErrorCode.unavailable.rawValue,
                              userInfo: [NSUnderlyingErrorKey: e, NSLocalizedDescriptionKey: "UNAVAILABLE"])
        XCTAssertEqual(FirebaseBankCalls.map(wrapped), .offline)
    }

    /// The Functions SDK fetches the ID token before it sends anything (FunctionsContext.swift `context(options:)`), and throws
    /// that failure unprocessed. With no network and an expired token, Auth's refresh fails with `AuthErrorCode.networkError`
    /// (AuthBackend.swift `call`: "must be a network error"). That is a connection problem, not a fault.
    func test_tokenRefreshWithNoNetwork_isOffline() {
        let under = NSError(domain: NSURLErrorDomain, code: NSURLErrorNotConnectedToInternet)
        let e = NSError(domain: AuthErrorDomain, code: AuthErrorCode.networkError.rawValue, userInfo: [NSUnderlyingErrorKey: under])
        XCTAssertEqual(FirebaseBankCalls.map(e), .offline)
        XCTAssertTrue(FirebaseBankCalls.isAuthNetworkError(e))
    }

    func test_otherAuthErrorsFromTheCallable_areNotOffline() {
        for code in [AuthErrorCode.internalError, .tooManyRequests, .webNetworkRequestFailed] {
            let e = NSError(domain: AuthErrorDomain, code: code.rawValue)
            XCTAssertEqual(FirebaseBankCalls.map(e), .retryable(code: "unknown", message: "Something went wrong. Please try again."))
            XCTAssertFalse(FirebaseBankCalls.isAuthNetworkError(e))
        }
        // The same code in another domain is not the auth network error.
        XCTAssertFalse(FirebaseBankCalls.isAuthNetworkError(NSError(domain: "other", code: AuthErrorCode.networkError.rawValue)))
    }

    /// A timeout reaches the app as `deadline-exceeded` with no underlying URL error (Functions.swift `processedError`), so a
    /// slow server cannot be told from no connection: it stays retryable.
    func test_callableTimeout_isNotOffline() {
        let timedOut = NSError(domain: FunctionsErrorDomain, code: FunctionsErrorCode.deadlineExceeded.rawValue,
                               userInfo: [NSLocalizedDescriptionKey: "DEADLINE EXCEEDED"])
        XCTAssertTrue(FirebaseBankCalls.map(timedOut).isRetryable)
        XCTAssertEqual(FirebaseBankCalls.map(NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)),
                       .retryable(code: "unknown", message: "Something went wrong. Please try again."))
    }
}

import Network

final class ConnectivityWatcherTests: XCTestCase {
    func test_onlyASatisfiedPathCountsAsConnected() {
        XCTAssertTrue(ConnectivityWatcher.isUsable(.satisfied))
        XCTAssertFalse(ConnectivityWatcher.isUsable(.unsatisfied))
        XCTAssertFalse(ConnectivityWatcher.isUsable(.requiresConnection))
    }
}
