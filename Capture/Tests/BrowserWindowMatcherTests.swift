import XCTest
@testable import Capture

final class BrowserWindowMatcherTests: XCTestCase {
    private let left = CGRect(x: 0, y: 25, width: 700, height: 900)
    private let right = CGRect(x: 700, y: 25, width: 700, height: 900)

    private func candidate(_ title: String?, _ bounds: CGRect?) -> BrowserWindowMatcher.Candidate {
        BrowserWindowMatcher.Candidate(title: title, bounds: bounds)
    }

    private func match(
        _ title: String?,
        _ bounds: CGRect?,
        in candidates: [BrowserWindowMatcher.Candidate]
    ) -> BrowserWindowMatcher.Match {
        BrowserWindowMatcher.match(BrowserWindowTarget(title: title, bounds: bounds), in: candidates)
    }

    func testBackgroundWindowIsMatchedInsteadOfTheFocusedOne() {
        // AX lists the focused window first.
        let windows = [
            candidate("News - Google Chrome - Work", left),
            candidate("Payroll - Audio playing - Google Chrome - Work", right),
        ]
        XCTAssertEqual(match("Payroll", right, in: windows), .unique(1))
        XCTAssertEqual(match("News", left, in: windows), .unique(0))
    }

    func testSameTitledWindowsAreToldApartByFrame() {
        let windows = [candidate("New Tab", left), candidate("New Tab", right)]
        XCTAssertEqual(match("New Tab", right, in: windows), .unique(1))
    }

    func testStackedWindowsWithTheSameTitleAreAmbiguous() {
        let windows = [candidate("Inbox", left), candidate("Inbox", left), candidate("News", right)]
        XCTAssertEqual(match("Inbox", left, in: windows), .ambiguous([0, 1]))
    }

    func testWindowThatIsStillMovingIsMatchedByItsUniqueTitle() {
        let windows = [candidate("News", left), candidate("Payroll", right)]
        XCTAssertEqual(match("Payroll", right.offsetBy(dx: 40, dy: 0), in: windows), .unique(1))
    }

    func testTitleThatChangedBetweenReadsIsMatchedByItsUniqueFrame() {
        let windows = [candidate("News", left), candidate("Payroll", right)]
        XCTAssertEqual(match("Loading", right, in: windows), .unique(1))
    }

    func testFrameAloneIsNotTrustedWhenAnotherWindowsFrameIsUnreadable() {
        let windows = [candidate("News", left), candidate(nil, nil)]
        XCTAssertEqual(match("Payroll", left, in: windows), .ambiguous([0]))
    }

    func testConflictingTitleAndFrameEvidenceIsAmbiguous() {
        let windows = [candidate("News", left), candidate("Payroll", right)]
        XCTAssertEqual(match("Payroll", left, in: windows), .ambiguous([0, 1]))
    }

    func testUnrecognisedWindowCouldBeAnyWindow() {
        let windows = [candidate("News", left), candidate("Payroll", right)]
        let elsewhere = CGRect(x: 300, y: 300, width: 400, height: 200)
        XCTAssertEqual(match("Search", elsewhere, in: windows), .ambiguous([0, 1]))
        XCTAssertEqual(match("Search", elsewhere, in: []), .ambiguous([]))
    }

    func testCanonicalTitleDropsBrowserTextButKeepsPageTitles() {
        XCTAssertEqual(BrowserWindowMatcher.canonicalTitle("  Weekly   sync - Google Chrome "), "weekly sync")
        XCTAssertEqual(BrowserWindowMatcher.canonicalTitle("Inbox - Microsoft\u{200B} Edge"), "inbox")
        XCTAssertEqual(BrowserWindowMatcher.canonicalTitle("Budget - 2026 - Draft"), "budget - 2026 - draft")
        XCTAssertNil(BrowserWindowMatcher.canonicalTitle("   "))
    }
}
