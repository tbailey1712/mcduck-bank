import XCTest
@testable import BankCore

@MainActor
final class ErrorReportingRound2Tests: XCTestCase {
    private let leak = "/accounts/member-1: Robin owes $5.00 to sam@example.com"

    func test_scrubField_aPathThenText_getsBothReductionAndScrub() {
        for input in [leak, "~/accounts/member-1: Robin owes $5.00 to sam@example.com", "file:///accounts/member-1: Robin owes $5.00 to sam@example.com"] {
            let out = ReportPolicy.scrubField(input)
            XCTAssertFalse(out.contains("5.00"), out)
            XCTAssertFalse(out.contains("sam@example.com"), out)
            XCTAssertFalse(out.contains("Robin"), out)
            XCTAssertFalse(out.contains("owes"), out)
            XCTAssertFalse(out.contains("/accounts"), out)
        }
        XCTAssertEqual(ReportPolicy.scrubField("/tmp/x Robin asked for $20.00: gift, robin@example.com"), "x Robin asked for [amount]: [removed]")
    }

    func test_scrubField_homeFolderOnly_orAccountNameAsLastComponent_isAPlaceholder() {
        for p in ["/Users/robin", "/Users/robin/", "~/robin/", "/home/robin", "/Users/robin/robin", "file:///Users/robin"] {
            let out = ReportPolicy.scrubField(p)
            XCTAssertFalse(out.contains("robin"), "\(p) -> \(out)")
            XCTAssertEqual(out, "[path]", p)
        }
        XCTAssertEqual(ReportPolicy.scrubField("/Users/robin/Desktop"), "Desktop")
    }

    func test_scrubField_fileUrls_areReducedLikePaths_andSpacesStayWhole() {
        XCTAssertEqual(ReportPolicy.scrubField("file:///Users/robin/Downloads/McDuck%20Bank.app/Contents/MacOS/McDuck%20Bank"), "McDuck Bank")
        XCTAssertEqual(ReportPolicy.scrubField("/Users/robin/Downloads/McDuck Bank.app/Contents/MacOS/McDuck Bank"), "McDuck Bank")
        XCTAssertFalse(ReportPolicy.scrub("opened file:///Users/robin/x/y.txt now").contains("robin"))
    }

    func test_scrub_aPathInsideTextDoesNotHideTheColonCut() {
        XCTAssertEqual(ReportPolicy.scrub("failed at /a/b/c: Robin owes $5.00"), "failed at [path]: [removed]")
    }

    func test_hostKeys_includeServerName() {
        XCTAssertNil(ReportPolicy.scrubContexts(["app": ["server_name": "robins-mac.local", "keep": 1]])["app"]?["server_name"])
        XCTAssertNotNil(ReportPolicy.scrubContexts(["app": ["server_name": "x", "keep": 1]])["app"]?["keep"])
    }

    func test_authConnectivityCodes_areNotReported() {
        XCTAssertFalse(ReportPolicy.shouldReport(domain: SDKErrorDomain.auth, code: 17061, source: .auth, hasServerMessage: false))
        XCTAssertFalse(ReportPolicy.shouldReport(domain: "org.openid.appauth.general", code: -5, source: .auth, hasServerMessage: false))
        for cancelled in [-3, -4] {
            XCTAssertFalse(ReportPolicy.shouldReport(domain: "org.openid.appauth.general", code: cancelled, source: .auth, hasServerMessage: false))
        }
        XCTAssertTrue(ReportPolicy.shouldReport(domain: "org.openid.appauth.general", code: -6, source: .auth, hasServerMessage: false))
        XCTAssertTrue(ReportPolicy.shouldReport(domain: "org.openid.appauth.general", code: -2, source: .auth, hasServerMessage: false))
        XCTAssertTrue(ReportPolicy.shouldReport(domain: SDKErrorDomain.auth, code: 17999, source: .auth, hasServerMessage: false))
    }

    func test_session_refreshRole_reportsAnUnrecognisedRole() async {
        let rec = RecordingReporter()
        let auth = FakeAuth()
        let s = Session(auth: auth, calls: FakeBankCalling(), reporter: rec)
        await s.signIn()
        XCTAssertEqual(rec.reports.count, 0)
        auth.claims = .success((bankId: "bank-1", role: "wizard", displayName: "Robin", email: "robin@example.com"))
        await s.refreshRole()
        XCTAssertEqual(rec.reports.map { "\($0.context.screen)/\($0.context.action ?? "-")" }, ["session/identity"])
        XCTAssertEqual(rec.reports.first?.error as? FixedFault, FixedFault("unrecognised-role"))
    }
}
