import XCTest
import WebKit
@testable import Detour

/// Who may send a tab to a `file://` URL (TASK-421): the pure rule both
/// navigation delegates and the tab's own share. `LocalFileIntegrationTests`
/// checks the wiring around it against real web views.
nonisolated final class LocalFileNavigationPolicyTests: XCTestCase {

    private let file = URL(fileURLWithPath: "/private/tmp/ui-review/index.html")
    private let other = URL(fileURLWithPath: "/Users/me/secret.html")
    private let web = URL(string: "https://example.com/")!

    @MainActor private func decision(_ url: URL?, mainFrame: Bool = true, type: WKNavigationType = .other,
                                     armed: URL? = nil, fromFile: Bool = false,
                                     entries: Set<URL> = []) -> LocalFileNavigationPolicy.Decision {
        LocalFileNavigationPolicy.decision(for: url, targetsMainFrame: mainFrame, navigationType: type,
                                           armedURL: armed, requesterIsLocalFile: fromFile, sessionEntryURLs: entries)
    }

    // MARK: - Not this policy's

    @MainActor func testOtherSchemesAreNotDecided() {
        XCTAssertEqual(decision(web), .notLocalFile)
        XCTAssertEqual(decision(URL(string: "detour://history/")), .notLocalFile)
        XCTAssertEqual(decision(nil), .notLocalFile)
        XCTAssertFalse(decision(web).allows, "not decided is not an allowance")
    }

    @MainActor func testTheSchemeIsMatchedWithoutCase() {
        XCTAssertTrue(LocalFile.isFileURL(URL(string: "FILE:///tmp/a.html")))
        XCTAssertTrue(LocalFile.isFileURL(file))
        XCTAssertFalse(LocalFile.isFileURL(web))
        XCTAssertFalse(LocalFile.isFileURL(nil))
        XCTAssertEqual(decision(URL(string: "File:///tmp/a.html")), .refused)
    }

    // MARK: - Arming

    @MainActor func testAnArmedTabLoadsItsFile() {
        XCTAssertEqual(decision(file, armed: file), .allowedByArming)
        // The same file, however WebKit spells it back.
        XCTAssertEqual(decision(URL(string: "file:///private/tmp/ui-review/./index.html#s1"), armed: file),
                       .allowedByArming)
        XCTAssertEqual(decision(URL(string: "file:///tmp/a%20b.html"), armed: URL(fileURLWithPath: "/tmp/a b.html")),
                       .allowedByArming)
    }

    @MainActor func testAnArmingIsForOneFileOnly() {
        XCTAssertEqual(decision(other, armed: file), .refused)
        XCTAssertEqual(decision(file, armed: web), .refused)
    }

    @MainActor func testAnUnarmedTabIsRefused() {
        XCTAssertEqual(decision(file), .refused)
        XCTAssertEqual(decision(file, type: .linkActivated), .refused)
        XCTAssertEqual(decision(file, type: .formSubmitted), .refused)
    }

    @MainActor func testArmingNeverReachesASubframe() {
        XCTAssertEqual(decision(file, mainFrame: false, armed: file), .refused)
    }

    // MARK: - A file page's own navigations

    @MainActor func testAFilePageMayOpenOtherFilesInAnyFrame() {
        XCTAssertEqual(decision(other, type: .linkActivated, fromFile: true), .allowedFromLocalFile)
        XCTAssertEqual(decision(other, mainFrame: false, fromFile: true), .allowedFromLocalFile)
        XCTAssertEqual(decision(other, fromFile: true), .allowedFromLocalFile)
    }

    @MainActor func testAWebPageMayNot() {
        for type: WKNavigationType in [.linkActivated, .formSubmitted, .other, .formResubmitted] {
            XCTAssertEqual(decision(file, type: type), .refused, "\(type.rawValue)")
            XCTAssertEqual(decision(file, mainFrame: false, type: type), .refused, "\(type.rawValue)")
        }
    }

    // MARK: - Revisits

    @MainActor func testBackForwardAndReloadRevisitASessionEntry() {
        XCTAssertEqual(decision(file, type: .backForward, entries: [web, file]), .allowedAsRevisit)
        XCTAssertEqual(decision(file, type: .reload, entries: [file]), .allowedAsRevisit)
    }

    @MainActor func testARevisitMustBeAnEntry() {
        XCTAssertEqual(decision(other, type: .backForward, entries: [file]), .refused,
                       "a redirect keeps the back/forward type: the URL itself must be in the list")
        XCTAssertEqual(decision(file, type: .linkActivated, entries: [file]), .refused,
                       "only back/forward and reload revisit")
        XCTAssertEqual(decision(file, mainFrame: false, type: .backForward, entries: [file]), .refused)
    }
}
