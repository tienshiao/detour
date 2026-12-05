import XCTest
import WebKit
@testable import Detour

/// A file page's link to another file, clicked with a modifier in a browser
/// window (TASK-422): it goes where the same click sends a web link
/// (`inPageLinkClickBranch`) — a Peek, a split pane, a background tab —
/// through the trusted load, while a web page's modifier click on a file link
/// is still refused. `LocalFileIntegrationTests` covers the tab's own
/// delegate; this suite needs the window's, which owns the selected tab's
/// web view.
///
/// The clicks are trusted mouse events (`AutomationInput`, the automation
/// endpoint's): WebKit gives a script's `MouseEvent` no modifier flags in the
/// navigation action (measured 2026-10-25, `QuarantineWindowTests`).
nonisolated final class LocalFileLinkClickTests: XCTestCase {

    private var appDelegate: AppDelegate!
    @MainActor private var store: TabStore { .shared }

    private var windowsBefore: Set<ObjectIdentifier> = []
    private var savedOptionCommandClick = true
    private var quickDetoursBefore: Set<ObjectIdentifier> = []
    private var space: Space!
    private var root: URL!
    private var indexURL: URL!
    private var secondURL: URL!

    @MainActor override func setUp() async throws {
        try await super.setUp()
        appDelegate = try XCTUnwrap(NSApp.delegate as? AppDelegate)
        windowsBefore = Set(browserWindows().map(ObjectIdentifier.init))
        quickDetoursBefore = Set(QuickDetourWindowController.openControllers.map(ObjectIdentifier.init))
        savedOptionCommandClick = QuickDetourSettings.shared.isOptionCommandClickEnabled
        QuickDetourSettings.shared.isOptionCommandClickEnabled = true
        let profileID = try XCTUnwrap(store.nonIncognitoSpaces.first).profileID
        space = store.addSpace(name: "Local File Clicks", emoji: "📄", colorHex: "007AFF", profileID: profileID)

        let fm = FileManager.default
        root = fm.temporaryDirectory.appendingPathComponent("LocalFileClick-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        indexURL = root.appendingPathComponent("index.html")
        secondURL = root.appendingPathComponent("second.html")
        try Data("""
            <html><head><title>Index</title></head><body>
            <a id="link" href="second.html">second</a>
            </body></html>
            """.utf8).write(to: indexURL)
        try Data("""
            <html><head><title>Second</title></head><body>
            <a id="link" href="index.html">index</a>
            </body></html>
            """.utf8).write(to: secondURL)
    }

    @MainActor override func tearDown() async throws {
        QuickDetourSettings.shared.isOptionCommandClickEnabled = savedOptionCommandClick
        for controller in QuickDetourWindowController.openControllers
        where !quickDetoursBefore.contains(ObjectIdentifier(controller)) {
            controller.closeDisposition = .discard
            controller.close()
        }
        for wc in browserWindows() where !windowsBefore.contains(ObjectIdentifier(wc)) {
            wc.sidebarSplitView.autosaveName = nil
            wc.window?.close()
        }
        if let space { store.deleteSpace(id: space.id) }
        space = nil
        store.undoManager.removeAllActions()
        if let root { try? FileManager.default.removeItem(at: root) }
        try await super.tearDown()
    }

    // MARK: - Fixtures

    @MainActor private func browserWindows() -> [BrowserWindowController] {
        NSApp.windows.compactMap { $0.windowController as? BrowserWindowController }.filter { $0.window?.isVisible == true }
    }

    @MainActor private func makeWindow() -> BrowserWindowController {
        let wc = BrowserWindowController(incognito: false)
        wc.sidebarSplitView.autosaveName = nil
        wc.setActiveSpace(id: space.id, selectTab: false)
        wc.showWindow(nil)
        appDelegate.registerWindowController(wc)
        return wc
    }

    /// The index file in a selected tab of `wc`, loaded as the user's request.
    @MainActor private func openIndex(in wc: BrowserWindowController) async throws -> BrowserTab {
        let tab = store.addTab(in: space, url: indexURL, allowingLocalFile: true)
        wc.selectTab(id: tab.id)
        try await waitForTitle("Index", of: tab)
        return tab
    }

    @MainActor private func waitForTitle(_ title: String, of tab: BrowserTab?) async throws {
        try await waitUntil("the page titled \(title)") {
            tab?.webView?.title == title && tab?.webView?.isLoading == false
        }
    }

    /// A person's click on `#link` with `modifiers` held.
    @MainActor private func click(in webView: WKWebView?, _ modifiers: NSEvent.ModifierFlags) async throws {
        let webView = try XCTUnwrap(webView)
        let window = try XCTUnwrap(webView.window)
        let point = try await AutomationInput.elementPoint("#link", in: webView)
        let returned = await AutomationInput.click(.webView(webView), at: point, in: window, button: .left,
                                                   modifiers: modifiers, count: 1, wait: .seconds(2))
        XCTAssertTrue(returned, "the click returned")
    }

    @MainActor private func tabs(showing url: URL) -> [BrowserTab] {
        space.tabs.filter { $0.url?.standardizedFileURL == url.standardizedFileURL }
    }

    @MainActor private func newQuickDetours() -> [QuickDetourWindowController] {
        QuickDetourWindowController.openControllers.filter { !quickDetoursBefore.contains(ObjectIdentifier($0)) }
    }

    /// Time for a click that should do nothing to have done something.
    @MainActor private func settle() async throws { try await Task.sleep(nanoseconds: 700_000_000) }

    // MARK: - A file page's modifier clicks

    @MainActor func testShiftClickOpensTheFileInAPeek() async throws {
        let wc = makeWindow()
        let tab = try await openIndex(in: wc)

        try await click(in: tab.webView, .shift)
        try await waitUntil("the Peek to open") { wc.peekOverlayView != nil && tab.peekTab != nil }
        try await waitForTitle("Second", of: tab.peekTab)

        XCTAssertEqual(tab.webView?.title, "Index", "the clicked tab stays on its page")
        XCTAssertTrue(tabs(showing: secondURL).isEmpty, "no tab besides the Peek")
        XCTAssertEqual(tab.peekURL?.standardizedFileURL, secondURL.standardizedFileURL)
    }

    @MainActor func testOptionClickOpensTheFileInASplitPane() async throws {
        let wc = makeWindow()
        let tab = try await openIndex(in: wc)

        try await click(in: tab.webView, .option)
        try await waitUntil("the split pane to open") { self.store.splitGroup(containing: tab.id, in: self.space) != nil }
        let group = try XCTUnwrap(store.splitGroup(containing: tab.id, in: space))
        let pane = try XCTUnwrap(group.members.first { $0.id != tab.id })
        try await waitForTitle("Second", of: pane)

        XCTAssertEqual(tab.webView?.title, "Index", "the clicked pane stays on its page")
        XCTAssertNil(wc.peekOverlayView)
    }

    @MainActor func testCmdClickOpensTheFileInABackgroundTab() async throws {
        let wc = makeWindow()
        let tab = try await openIndex(in: wc)

        try await click(in: tab.webView, .command)
        try await waitUntil("the background tab to open") { !self.tabs(showing: self.secondURL).isEmpty }
        try await waitForTitle("Second", of: tabs(showing: secondURL).first)

        XCTAssertEqual(wc.selectedTabID, tab.id, "in the background")
        XCTAssertEqual(tab.webView?.title, "Index")
    }

    /// Opt-Cmd opens a Quick Detour on the page's profile with the file
    /// (TASK-423), as it does a web link.
    @MainActor func testOptionCmdClickOpensTheFileInAQuickDetour() async throws {
        let wc = makeWindow()
        let tab = try await openIndex(in: wc)

        try await click(in: tab.webView, [.command, .option])
        try await waitUntil("the Quick Detour to open") { self.newQuickDetours().count == 1 }
        let quickDetour = try XCTUnwrap(newQuickDetours().first)
        try await waitForTitle("Second", of: quickDetour.tab)

        XCTAssertEqual(quickDetour.tab?.url?.standardizedFileURL, secondURL.standardizedFileURL)
        XCTAssertTrue(quickDetour.profile === space.profile, "the page's profile")
        XCTAssertTrue(tabs(showing: secondURL).isEmpty, "no tab")
        XCTAssertNil(store.splitGroup(containing: tab.id, in: space), "Option within Opt-Cmd is no split")
        XCTAssertEqual(tab.webView?.title, "Index", "the clicked tab stays on its page")
    }

    /// With the Opt-Cmd setting off, Opt-Cmd is a Cmd-click, as for a web link.
    @MainActor func testOptionCmdClickWithTheSettingOffOpensABackgroundTab() async throws {
        QuickDetourSettings.shared.isOptionCommandClickEnabled = false
        let wc = makeWindow()
        let tab = try await openIndex(in: wc)

        try await click(in: tab.webView, [.command, .option])
        try await waitUntil("the background tab to open") { !self.tabs(showing: self.secondURL).isEmpty }
        try await waitForTitle("Second", of: tabs(showing: secondURL).first)

        XCTAssertEqual(wc.selectedTabID, tab.id)
        XCTAssertTrue(newQuickDetours().isEmpty, "no Quick Detour")
    }

    /// The link menu's Open Link in Quick Detour, as `createWebViewWith`
    /// hands it a file page's file link (vouched for), and a file nobody
    /// vouched for, which opens nothing rather than an empty window.
    @MainActor func testOpenLinkInQuickDetourFromTheMenuOpensAVouchedForFileOnly() async throws {
        let wc = makeWindow()
        let tab = try await openIndex(in: wc)
        let webView = try XCTUnwrap(tab.webView)

        wc.openLinkInQuickDetourFromMenu(secondURL, firing: webView, in: space)
        try await settle()
        XCTAssertTrue(newQuickDetours().isEmpty, "an unvouched file opens nothing")
        XCTAssertTrue(tabs(showing: secondURL).isEmpty)

        wc.openLinkInQuickDetourFromMenu(secondURL, firing: webView, in: space, allowingLocalFile: true)
        try await waitUntil("the Quick Detour to open") { self.newQuickDetours().count == 1 }
        try await waitForTitle("Second", of: newQuickDetours().first?.tab)
        XCTAssertTrue(tabs(showing: secondURL).isEmpty, "no tab")
    }

    // MARK: - With a Peek up

    /// Shift-click inside a Peek navigates the Peek, as a web link does there.
    @MainActor func testAFileLinkInsideAPeekNavigatesThePeek() async throws {
        let wc = makeWindow()
        let tab = try await openIndex(in: wc)
        try await click(in: tab.webView, .shift)
        try await waitUntil("the Peek to open") { wc.peekOverlayView != nil && tab.peekTab != nil }
        let peek = try XCTUnwrap(tab.peekTab)
        try await waitForTitle("Second", of: peek)

        try await click(in: peek.webView, .shift)
        try await waitForTitle("Index", of: peek)

        XCTAssertNotNil(wc.peekOverlayView, "the Peek stays up")
        XCTAssertTrue(peek === tab.peekTab, "the same Peek")
        XCTAssertEqual(space.tabs.count, 1, "no tab opened")
    }

    /// A Peek of a file loads only through the trusted load; Detour's own
    /// recorded Peek URL is one.
    @MainActor func testAPeekOfAFileNeedsTheTrustedLoad() async throws {
        let wc = makeWindow()
        let tab = store.addTab(in: space, url: URL(string: "about:blank")!)
        wc.selectTab(id: tab.id)
        try await waitUntil("the tab to settle") { tab.webView?.isLoading == false }

        wc.showPeekOverlay(url: secondURL)
        try await settle()
        XCTAssertNil(tab.peekTab, "a plain Peek of a file opens nothing")
        XCTAssertNil(wc.peekOverlayView)
        XCTAssertNil(tab.peekURL, "nor records a Peek URL a re-present would trust")

        wc.showPeekOverlay(url: indexURL, allowingLocalFile: true)
        try await waitForTitle("Index", of: tab.peekTab)
        XCTAssertNil(tab.peekTab?.armedLocalFileURL, "the arming is spent by the load it let through")
    }

    // MARK: - A web page's modifier clicks

    @MainActor func testAWebPagesModifierClicksOnAFileLinkAreRefused() async throws {
        let wc = makeWindow()
        let tab = store.addTab(in: space)
        wc.selectTab(id: tab.id)
        let webView = try XCTUnwrap(tab.webView)
        let webURL = URL(string: "https://example.invalid/page")!
        try await loadHTMLStringAndWait(
            webView, html: "<html><head><title>Web</title></head><body><a id='link' href='\(secondURL.absoluteString)'>file</a></body></html>",
            baseURL: webURL)
        XCTAssertTrue(webView.navigationDelegate === wc, "the window decides the clicks")

        for modifiers: NSEvent.ModifierFlags in [.shift, .option, .command, [.command, .option], []] {
            try await click(in: webView, modifiers)
        }
        try await settle()

        XCTAssertNil(wc.peekOverlayView, "no Peek")
        XCTAssertNil(tab.peekTab)
        XCTAssertNil(store.splitGroup(containing: tab.id, in: space), "no split")
        XCTAssertTrue(tabs(showing: secondURL).isEmpty, "no tab")
        XCTAssertEqual(space.tabs.count, 1)
        XCTAssertEqual(webView.url, webURL, "the page stayed")
    }
}
