import XCTest
@testable import Detour

/// TASK-416: which page Print prints, when it can, and what a page's own
/// `window.print()` gets.
nonisolated final class PagePrintRulesTests: XCTestCase {

    private let a = UUID()
    private let b = UUID()

    @MainActor func testPrintTargetsThePeekInFrontElseTheSelectedTab() {
        let selected = PagePrintRules.Page(id: a, hasDocument: true)
        let peek = PagePrintRules.Page(id: b, hasDocument: true)
        XCTAssertEqual(PagePrintRules.menuTarget(selected: selected, presentedPeek: peek), peek)
        XCTAssertEqual(PagePrintRules.menuTarget(selected: selected, presentedPeek: nil), selected)
        XCTAssertNil(PagePrintRules.menuTarget(selected: nil, presentedPeek: nil))
    }

    @MainActor func testPrintNeedsALoadedPageAndNoSheet() {
        let loaded = PagePrintRules.Page(id: a, hasDocument: true)
        let notLoaded = PagePrintRules.Page(id: a, hasDocument: false)
        XCTAssertTrue(PagePrintRules.canPrint(loaded, windowHasSheet: false))
        XCTAssertFalse(PagePrintRules.canPrint(loaded, windowHasSheet: true), "a panel or another sheet is up")
        XCTAssertFalse(PagePrintRules.canPrint(notLoaded, windowHasSheet: false), "nothing committed yet")
        XCTAssertFalse(PagePrintRules.canPrint(nil, windowHasSheet: false), "no tab selected")
    }

    @MainActor func testScriptPrintOpensThePanelOnlyForAPageTheWindowShowsLive() {
        func decide(caller: UUID?, live: [UUID], visible: Bool = true, sheet: Bool = false, throttle: Bool = true)
            -> PagePrintRules.ScriptPrintDecision {
            PagePrintRules.scriptPrintDecision(callerID: caller, livePageIDs: live, windowIsVisible: visible,
                                               windowHasSheet: sheet, throttleAllows: throttle)
        }
        XCTAssertEqual(decide(caller: a, live: [a]), .showPanel)
        XCTAssertEqual(decide(caller: b, live: [a, b]), .showPanel, "the other pane of a split, or the Peek")
        XCTAssertEqual(decide(caller: b, live: [a]), .refuse(.notShown), "a background or unselected tab")
        XCTAssertEqual(decide(caller: nil, live: [a]), .refuse(.notShown), "a page this window does not know")
        XCTAssertEqual(decide(caller: a, live: [a], visible: false), .refuse(.windowNotVisible))
        XCTAssertEqual(decide(caller: a, live: [a], sheet: true), .refuse(.sheetUp))
        XCTAssertEqual(decide(caller: a, live: [a], throttle: false), .refuse(.throttled))
        XCTAssertEqual(decide(caller: b, live: [a], visible: false, sheet: true, throttle: false), .refuse(.notShown),
                       "not being shown is the first reason")
    }

    // MARK: - Throttle

    @MainActor private var pageA: ScriptPrintThrottle.PageKey { .init(tabID: a, url: URL(string: "https://one.example/x")) }
    @MainActor private var pageB: ScriptPrintThrottle.PageKey { .init(tabID: b, url: URL(string: "https://one.example/x")) }

    @MainActor func testOnePanelPerPageAtATime() {
        var throttle = ScriptPrintThrottle()
        XCTAssertTrue(throttle.allows(pageA, now: 0))
        throttle.panelDidOpen(for: pageA)
        XCTAssertFalse(throttle.allows(pageA, now: 0), "its panel is up")
        XCTAssertTrue(throttle.allows(pageB, now: 0), "another tab is not held back")
    }

    @MainActor func testTheBackOffDoublesUpTo32Seconds() {
        var throttle = ScriptPrintThrottle()
        var now: TimeInterval = 100
        var expected: [TimeInterval] = []
        var measured: [TimeInterval] = []
        for streak in 1...8 {
            throttle.panelDidOpen(for: pageA)
            throttle.panelDidClose(for: pageA, now: now)
            expected.append(min(pow(2, Double(streak - 1)), 32))
            // The first moment it is allowed again.
            var wait: TimeInterval = 0
            while !throttle.allows(pageA, now: now + wait) { wait += 0.5 }
            measured.append(wait)
            now += wait
        }
        XCTAssertEqual(measured, expected)
    }

    @MainActor func testAQuietMinuteResetsTheBackOffAndDropsTheRecord() {
        var throttle = ScriptPrintThrottle()
        for t in [0.0, 2.0, 5.0] {
            throttle.panelDidOpen(for: pageA)
            throttle.panelDidClose(for: pageA, now: t)
        }
        XCTAssertFalse(throttle.allows(pageA, now: 5 + 3.9), "third in a row: 4 s")
        throttle.panelDidOpen(for: pageB)
        throttle.panelDidClose(for: pageB, now: 5 + 61)
        XCTAssertEqual(throttle.recordCount, 1, "the quiet page's record is gone")
        throttle.panelDidOpen(for: pageA)
        throttle.panelDidClose(for: pageA, now: 5 + 61)
        XCTAssertTrue(throttle.allows(pageA, now: 5 + 62), "after a quiet minute it starts at 1 s again")
    }

    @MainActor func testAnotherSiteInTheSameTabStartsAfresh() {
        var throttle = ScriptPrintThrottle()
        throttle.panelDidOpen(for: pageA)
        throttle.panelDidClose(for: pageA, now: 0)
        XCTAssertFalse(throttle.allows(pageA, now: 0.5))
        XCTAssertTrue(throttle.allows(.init(tabID: a, url: URL(string: "https://two.example/")), now: 0.5))
        XCTAssertFalse(throttle.allows(.init(tabID: a, url: URL(string: "https://one.example/other")), now: 0.5),
                       "the same site on another path is the same page")
    }

    @MainActor func testJobTitleIsTheTitleAsItIsElseTheHost() {
        XCTAssertEqual(PagePrinter.jobTitle(title: " Boarding pass ", url: URL(string: "https://air.example/x")),
                       "Boarding pass")
        XCTAssertEqual(PagePrinter.jobTitle(title: "", url: URL(string: "https://air.example/x")), "air.example")
        XCTAssertEqual(PagePrinter.jobTitle(title: "a/b: c", url: nil), "a/b: c",
                       "kept as it is: AppKit prints it in the header, and Save as PDF copes with / and :")
        XCTAssertEqual(PagePrinter.jobTitle(title: nil, url: nil), "Untitled")
        XCTAssertEqual(PagePrinter.jobTitle(title: nil, url: URL(fileURLWithPath: "/tmp/pass.html")), "pass.html")
        XCTAssertEqual(PagePrinter.jobTitle(title: nil, url: URL(string: "data:text/html,hi")), "Untitled")
        XCTAssertEqual(PagePrinter.jobTitle(title: nil, url: URL(string: "about:blank")), "Untitled")
    }
}
