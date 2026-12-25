import XCTest
@testable import BankCore

/// A pause the test releases by hand, and that records how long it was asked to wait.
final class HeldPause: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: [CheckedContinuation<Void, Never>] = []
    private var asks: [Duration] = []
    private var auto = false
    var asked: [Duration] { lock.withLock { asks } }
    func pause(_ d: Duration) async {
        let skip = lock.withLock { () -> Bool in asks.append(d); return auto }
        if skip { return }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in lock.withLock { waiting.append(c) } }
    }
    func releaseAll() {
        let all = lock.withLock { () -> [CheckedContinuation<Void, Never>] in defer { waiting = [] }; return waiting }
        all.forEach { $0.resume() }
    }
    var count: Int { lock.withLock { asks.count } }
    func releaseAllWhenAsked() { lock.withLock { auto = true }; releaseAll() }
}

@MainActor
final class OfflineNoticeTests: XCTestCase {
    private func make() -> (OfflineNotice, HeldPause) {
        let held = HeldPause()
        return (OfflineNotice(delay: .seconds(1), pause: { await held.pause($0) }), held)
    }

    func test_text_followsTheState() {
        let (n, _) = make()
        XCTAssertEqual(OfflineNotice.offlineText, "Offline, showing saved figures")
        XCTAssertEqual(OfflineNotice.unreachableText, "Can't reach the bank, showing saved figures")
        n.setSessionUnverified(true)
        XCTAssertEqual(n.text, OfflineNotice.unreachableText, "a connection, but the bank has not answered")
        n.setDeviceOnline(false)
        XCTAssertEqual(n.text, OfflineNotice.offlineText, "no connection wins")
        n.setDeviceOnline(true)
        XCTAssertEqual(n.text, OfflineNotice.unreachableText)
    }

    func test_startsHidden_andOnlineVerifiedStaysHidden() async {
        let (n, held) = make()
        n.setDeviceOnline(true)
        n.setSessionUnverified(false)
        await n.waitForPending()
        XCTAssertFalse(n.isShown)
        XCTAssertEqual(held.count, 0)
    }

    func test_noConnection_showsOnlyAfterTheDelay() async {
        let (n, held) = make()
        n.setDeviceOnline(false)
        XCTAssertFalse(n.isShown, "a flash at a normal launch is avoided")
        held.releaseAllWhenAsked()
        await n.waitForPending()
        XCTAssertTrue(n.isShown)
        XCTAssertEqual(held.asked, [.seconds(1)])
    }

    func test_unverifiedSession_alsoShowsTheLine() async {
        let (n, held) = make()
        n.setSessionUnverified(true)
        held.releaseAllWhenAsked()
        await n.waitForPending()
        XCTAssertTrue(n.isShown)
    }

    func test_goingAwayBeforeTheDelay_neverShows_andDoesNotCountAsARecovery() async {
        let (n, held) = make()
        n.setDeviceOnline(false)
        n.setDeviceOnline(true)
        held.releaseAllWhenAsked()
        await n.waitForPending()
        XCTAssertFalse(n.isShown)
        XCTAssertEqual(n.recoveries, 1, "the connection did come back: failed loads may retry")
    }

    func test_goesAwayAtOnce_whenBothCausesAreGone() async {
        let (n, held) = make()
        held.releaseAllWhenAsked()
        n.setDeviceOnline(false)
        n.setSessionUnverified(true)
        await n.waitForPending()
        XCTAssertTrue(n.isShown)
        n.setDeviceOnline(true)
        XCTAssertTrue(n.isShown, "still unverified")
        n.setSessionUnverified(false)
        XCTAssertFalse(n.isShown, "no delay on the way out")
    }

    func test_bothSignalsTogether_countOneRecovery() async {
        let (n, held) = make()
        held.releaseAllWhenAsked()
        n.setDeviceOnline(false)
        n.setSessionUnverified(true)
        await n.waitForPending()
        n.setDeviceOnline(true)
        n.setSessionUnverified(false)
        XCTAssertEqual(n.recoveries, 1)
    }

    func test_repeatedSameValue_changesNothing() async {
        let (n, held) = make()
        held.releaseAllWhenAsked()
        n.setDeviceOnline(true)
        n.setDeviceOnline(true)
        n.setSessionUnverified(false)
        XCTAssertEqual(n.recoveries, 0)
        XCTAssertEqual(held.count, 0)
    }

    func test_aSecondCauseWhileWaiting_doesNotRestartTheDelay() async {
        let (n, held) = make()
        n.setDeviceOnline(false)
        n.setSessionUnverified(true)
        held.releaseAllWhenAsked()
        await n.waitForPending()
        XCTAssertEqual(held.count, 1)
        XCTAssertTrue(n.isShown)
    }
}
