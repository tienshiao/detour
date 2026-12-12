import GRDB
import PDFKit
import WebKit
import XCTest
@testable import Detour

/// TASK-416 in a real browser window: File › Print and a page's own
/// `window.print()`. The presenter is replaced by one that prints to a PDF
/// file with no panel: the real panel would print to the default printer.
nonisolated final class PagePrintingWindowTests: XCTestCase {

    private var controller: BrowserWindowController?
    private var createdTabs: [BrowserTab] = []
    private var savedPresenter: PagePrinter.Presenter?
    private var savedNow: (() -> TimeInterval)?
    private var outputDirectory: URL!
    /// Every operation the presenter was handed, with the file it wrote.
    private var printed: [(jobTitle: String, file: URL)] = []
    /// When set, the presenter keeps the completion here instead of running.
    private var holdCompletions = false
    private var heldCompletions: [PagePrinter.Completion] = []
    private var dropCompletions = false
    private var clock: TimeInterval = 1000
    private var savedDefaults: UserDefaults?
    private var defaultsSuite = ""

    @MainActor override func setUp() async throws {
        try await super.setUp()
        outputDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("PagePrintingWindowTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
        savedPresenter = PagePrinter.presenter
        savedNow = PagePrinter.now
        // The print options' remembered choice, in a suite of this test's own.
        savedDefaults = PrintOptionsAccessory.defaults
        defaultsSuite = "PagePrintingWindowTests-\(UUID().uuidString)"
        PrintOptionsAccessory.defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
        PagePrinter.scriptThrottle = ScriptPrintThrottle()
        PagePrinter.now = { [unowned self] in clock }
        PagePrinter.presenter = { [unowned self] operation, window, completion in
            if dropCompletions { return }
            if holdCompletions {
                heldCompletions.append(completion)
                return
            }
            let file = outputDirectory.appendingPathComponent("\(printed.count).pdf")
            operation.printInfo.jobDisposition = .save
            operation.printInfo.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = file
            printed.append((operation.jobTitle ?? "", file))
            PagePrinter.run(operation, in: window, showsPanel: false, completion: completion)
        }
    }

    @MainActor override func tearDown() async throws {
        if let savedPresenter { PagePrinter.presenter = savedPresenter }
        if let savedNow { PagePrinter.now = savedNow }
        if let savedDefaults { PrintOptionsAccessory.defaults = savedDefaults }
        UserDefaults().removePersistentDomain(forName: defaultsSuite)
        PagePrinter.scriptThrottle = ScriptPrintThrottle()
        for completion in heldCompletions { completion(false) }
        heldCompletions.removeAll()
        controller?.window?.close()
        controller = nil
        for tab in createdTabs { tab.teardown() }
        createdTabs.removeAll()
        try? FileManager.default.removeItem(at: outputDirectory)
        try await super.tearDown()
    }

    // MARK: - Helpers

    @MainActor private func makeWindow() throws -> (BrowserWindowController, Space) {
        let wc = BrowserWindowController(incognito: true)
        controller = wc
        wc.sidebarSplitView.autosaveName = nil
        wc.showWindow(nil)
        return (wc, try XCTUnwrap(wc.activeSpace))
    }

    @MainActor private func addTab(in wc: BrowserWindowController, _ space: Space) -> BrowserTab {
        let tab = wc.store.addTab(in: space)
        createdTabs.append(tab)
        return tab
    }

    private static func longPage(_ marker: String) -> String {
        var body = "<h1>\(marker)-FIRST</h1>"
        for i in 1...200 { body += "<p>\(marker) paragraph \(i): lorem ipsum dolor sit amet, consectetur.</p>" }
        body += "<p>\(marker)-LAST</p>"
        return "<!doctype html><html><head><title>\(marker) Title</title></head><body>\(body)</body></html>"
    }

    @MainActor private func load(_ html: String, in tab: BrowserTab, url: String = "https://print.example/doc") async throws {
        let webView = try XCTUnwrap(tab.webView)
        try await loadHTMLStringAndWait(webView, html: html, baseURL: URL(string: url))
        // WebKit sets `title` a little after the load finishes.
        if html.contains("<title>") {
            try await waitUntil("the title is set") { !(webView.title ?? "").isEmpty }
        }
    }

    @MainActor private func pdfText(_ index: Int) throws -> (pages: Int, text: String) {
        let document = try XCTUnwrap(PDFDocument(url: printed[index].file), "no PDF was written")
        return (document.pageCount, document.string ?? "")
    }

    @MainActor private func waitForPrints(_ count: Int) async throws {
        try await waitUntil("\(count) print(s) written", timeout: 15) {
            printed.count >= count && printed.prefix(count).allSatisfy {
                FileManager.default.fileExists(atPath: $0.file.path)
            }
        }
    }

    // MARK: - File › Print

    @MainActor func testPrintIsEnabledOnlyOnceThePageHasLoaded() async throws {
        let (wc, space) = try makeWindow()
        XCTAssertFalse(wc.canPrintPage, "no tab selected")
        let tab = addTab(in: wc, space)
        wc.selectTab(id: tab.id)
        XCTAssertFalse(wc.canPrintPage, "nothing committed yet")
        try await load(Self.longPage("A"), in: tab)
        XCTAssertTrue(wc.canPrintPage)

        let item = NSMenuItem(title: "Print…", action: #selector(BrowserWindowController.printPage(_:)),
                              keyEquivalent: "p")
        XCTAssertTrue(wc.validateMenuItem(item), "the registry's rule answers the menu item")
    }

    @MainActor func testPrintPrintsTheWholePageWithTitleAndAddress() async throws {
        let (wc, space) = try makeWindow()
        let tab = addTab(in: wc, space)
        wc.selectTab(id: tab.id)
        try await load(Self.longPage("Whole"), in: tab, url: "https://print.example/whole/page")

        wc.printPage(nil)
        try await waitForPrints(1)

        let (pages, text) = try pdfText(0)
        XCTAssertGreaterThan(pages, 3, "every page, not the visible part")
        XCTAssertTrue(text.contains("Whole-FIRST"))
        XCTAssertTrue(text.contains("Whole-LAST"))
        let firstPage = try XCTUnwrap(PDFDocument(url: printed[0].file)?.page(at: 0)?.string)
        XCTAssertEqual(firstPage.components(separatedBy: "Whole Title").count - 1, 1,
                       "the title once in the header (AppKit's), not again from a header of ours")
        XCTAssertEqual(firstPage.components(separatedBy: "https://print.example/whole/page").count - 1, 1,
                       "the address once, in the footer")
        XCTAssertEqual(printed[0].jobTitle, "Whole Title", "Save as PDF proposes the title")
        XCTAssertTrue(wc.isIncognito)
        XCTAssertTrue(HistoryDatabase.shared.visits(spaceIDs: [space.id.uuidString], limit: 10).isEmpty,
                      "printing from a Private window records nothing")
    }

    /// Printing from a Private window, from the menu and from the page's own
    /// `window.print()`, writes nothing to the session database or history
    /// (TASK-416 #8). The session database's connection counts every row it
    /// writes (`totalChangesCount`); a save scheduled by printing would land
    /// within a second, so the count is read again after that.
    @MainActor func testPrintingFromAPrivateWindowWritesNothingToTheSessionOrHistory() async throws {
        let (wc, space) = try makeWindow()
        XCTAssertTrue(wc.isIncognito)
        let tab = addTab(in: wc, space)
        wc.selectTab(id: tab.id)
        try await load(Self.longPage("Private"), in: tab, url: "https://print.example/private")
        let webView = try XCTUnwrap(tab.webView)

        // Write what opening the window and the tab scheduled, then wait out a
        // save delay and check nothing else is still writing.
        wc.store.saveNow()
        let sessionDB = wc.store.appDB.dbQueue
        let settled = try await sessionDB.read { $0.totalChangesCount }
        try await Task.sleep(for: .milliseconds(1500))
        let before = try await sessionDB.read { $0.totalChangesCount }
        XCTAssertEqual(before, settled, "precondition: nothing writes the session while the page sits there")

        wc.printPage(nil)
        try await waitForPrints(1)
        clock += 120  // past any back-off from an earlier test's page
        webView.evaluateJavaScript("window.print(); 'returned'") { _, _ in }
        try await waitForPrints(2)
        try await Task.sleep(for: .milliseconds(1500))

        let after = try await sessionDB.read { $0.totalChangesCount }
        XCTAssertEqual(after, before, "printing wrote nothing to the session database")
        let session = wc.store.appDB.loadSession()
        XCTAssertFalse(session?.spaces.contains { $0.0.id == space.id.uuidString } ?? false,
                       "the Private space has no row")
        XCTAssertFalse(session?.spaces.contains { $0.1.contains { $0.id == tab.id.uuidString } } ?? false,
                       "nor its tab")
        XCTAssertTrue(HistoryDatabase.shared.visits(spaceIDs: [space.id.uuidString], limit: 10).isEmpty,
                      "and history records nothing")
    }

    /// The header shows the page's own title, "/" and ":" included: AppKit
    /// prints the job title there, so it must not be cleaned up for a file name.
    @MainActor func testTheHeaderShowsTheTitleAsItIs() async throws {
        let (wc, space) = try makeWindow()
        let tab = addTab(in: wc, space)
        wc.selectTab(id: tab.id)
        try await load("<title>Meeting at 10:30 / Notes</title><p>NOTES-BODY</p>", in: tab)

        wc.printPage(nil)
        try await waitForPrints(1)

        XCTAssertEqual(printed[0].jobTitle, "Meeting at 10:30 / Notes")
        let firstPage = try XCTUnwrap(PDFDocument(url: printed[0].file)?.page(at: 0)?.string)
        XCTAssertTrue(firstPage.contains("Meeting at 10:30 / Notes"), "the real title in the header: \(firstPage)")
        XCTAssertFalse(firstPage.contains("10-30"))
    }

    /// With "Print headers and footers" turned off in the panel last time,
    /// the page prints without its title and address.
    @MainActor func testWithHeadersAndFootersOffThePrintoutHasNoTitleOrAddress() async throws {
        PrintOptionsAccessory.printsHeadersAndFootersPreference = false
        let (wc, space) = try makeWindow()
        let tab = addTab(in: wc, space)
        wc.selectTab(id: tab.id)
        try await load(Self.longPage("Bare"), in: tab, url: "https://print.example/bare/page")

        wc.printPage(nil)
        try await waitForPrints(1)

        let (pages, text) = try pdfText(0)
        XCTAssertGreaterThan(pages, 3)
        XCTAssertTrue(text.contains("Bare-FIRST"))
        XCTAssertFalse(text.contains("Bare Title"), "no title in the header")
        XCTAssertFalse(text.contains("print.example/bare"), "no address in the footer")
    }

    @MainActor func testPrintIsDisabledWhileASheetIsUp() async throws {
        let (wc, space) = try makeWindow()
        let tab = addTab(in: wc, space)
        wc.selectTab(id: tab.id)
        try await load(Self.longPage("S"), in: tab)
        let window = try XCTUnwrap(wc.window)
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled],
                             backing: .buffered, defer: false)
        window.beginSheet(sheet, completionHandler: nil)
        try await waitUntil("the sheet is attached") { window.attachedSheet != nil }
        XCTAssertFalse(wc.canPrintPage)
        wc.printPage(nil)
        XCTAssertTrue(printed.isEmpty)
        window.endSheet(sheet)
        try await waitUntil("the sheet is gone") { window.attachedSheet == nil }
        XCTAssertTrue(wc.canPrintPage)
    }

    @MainActor func testInASplitPrintPrintsTheFocusedPane() async throws {
        let (wc, space) = try makeWindow()
        let left = addTab(in: wc, space)
        let right = addTab(in: wc, space)
        wc.store.createSplit(draggedTabID: right.id, targetTabID: left.id, edge: .right, in: space)
        wc.selectTab(id: left.id)
        try await load(Self.longPage("LeftPane"), in: left)
        try await load(Self.longPage("RightPane"), in: right)
        wc.selectTab(id: right.id)
        XCTAssertEqual(wc.selectedTabID, right.id)

        wc.printPage(nil)
        try await waitForPrints(1)

        let text = try pdfText(0).text
        XCTAssertTrue(text.contains("RightPane-FIRST"))
        XCTAssertFalse(text.contains("LeftPane"), "only the focused pane")
    }

    @MainActor func testWithAPeekUpPrintPrintsThePeek() async throws {
        let (wc, space) = try makeWindow()
        let host = addTab(in: wc, space)
        wc.selectTab(id: host.id)
        try await load(Self.longPage("Host"), in: host)
        wc.showPeekOverlay(url: URL(string: "https://peeked.example.org/")!)
        let peek = try XCTUnwrap(host.peekTab)
        try await load(Self.longPage("Peeked"), in: peek, url: "https://peeked.example.org/")

        wc.printPage(nil)
        try await waitForPrints(1)

        let text = try pdfText(0).text
        XCTAssertTrue(text.contains("Peeked-FIRST"))
        XCTAssertFalse(text.contains("Host-FIRST"))
        wc.closePeekOverlay()
    }

    @MainActor func testAPDFShownInATabPrintsAllItsPages() async throws {
        let (wc, space) = try makeWindow()
        let tab = addTab(in: wc, space)
        wc.selectTab(id: tab.id)
        let source = outputDirectory.appendingPathComponent("source.pdf")
        try Self.writePDF(pages: ["PDF-PAGE-ONE", "PDF-PAGE-TWO", "PDF-PAGE-THREE"], to: source)
        let webView = try XCTUnwrap(tab.webView)
        try await NavigationWaiter().navigate(webView, timeout: 10) {
            $0.loadFileURL(source, allowingReadAccessTo: self.outputDirectory)
        }
        try await waitUntil("the PDF is committed") { wc.canPrintPage }

        wc.printPage(nil)
        try await waitForPrints(1)

        let (pages, text) = try pdfText(0)
        XCTAssertGreaterThanOrEqual(pages, 3)
        for marker in ["PDF-PAGE-ONE", "PDF-PAGE-TWO", "PDF-PAGE-THREE"] {
            XCTAssertTrue(text.contains(marker), "\(marker) printed")
        }
    }

    @MainActor func testTheHistoryPagePrints() async throws {
        let (wc, space) = try makeWindow()
        let tab = wc.store.addTab(in: space, internalPage: .history)
        createdTabs.append(tab)
        wc.selectTab(id: tab.id)
        try await waitUntil("the History page loaded", timeout: 15) {
            wc.canPrintPage && tab.webView?.isLoading == false && tab.webView?.title == "History"
        }

        wc.printPage(nil)
        try await waitForPrints(1)

        let (pages, text) = try pdfText(0)
        XCTAssertGreaterThanOrEqual(pages, 1)
        XCTAssertTrue(text.contains("History"), "the page, not a blank sheet: \(text.prefix(200))")
        XCTAssertTrue(text.contains("detour://"), "its address in the footer")
    }

    /// A PDF with one page per string.
    @MainActor private static func writePDF(pages: [String], to url: URL) throws {
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let context = try XCTUnwrap(CGContext(url as CFURL, mediaBox: &box, nil))
        for text in pages {
            context.beginPDFPage(nil)
            let graphics = NSGraphicsContext(cgContext: context, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = graphics
            NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 36)])
                .draw(at: CGPoint(x: 72, y: 600))
            NSGraphicsContext.restoreGraphicsState()
            context.endPDFPage()
        }
        context.closePDF()
    }

    // MARK: - window.print()

    @MainActor func testWindowPrintOpensOnePanelAndThePageWaitsForIt() async throws {
        let (wc, space) = try makeWindow()
        let tab = addTab(in: wc, space)
        wc.selectTab(id: tab.id)
        try await load(Self.longPage("Script"), in: tab)
        let webView = try XCTUnwrap(tab.webView)
        holdCompletions = true

        var returned = false
        webView.evaluateJavaScript("window.print(); 'returned'") { _, _ in returned = true }
        try await waitUntil("the panel is asked for") { heldCompletions.count == 1 }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(returned, "print() blocks the page while the panel is up")

        heldCompletions.removeFirst()(false)
        try await waitUntil("print() returns once the panel is gone") { returned }
        XCTAssertEqual(heldCompletions.count, 0)
    }

    @MainActor func testWindowPrintFromAnUnselectedTabDoesNothing() async throws {
        let (wc, space) = try makeWindow()
        let background = addTab(in: wc, space)
        let front = addTab(in: wc, space)
        wc.selectTab(id: background.id)
        try await load(Self.longPage("Background"), in: background)
        wc.selectTab(id: front.id)
        try await load(Self.longPage("Front"), in: front)
        let backgroundView = try XCTUnwrap(background.webView)
        XCTAssertTrue(backgroundView.uiDelegate === wc, "the window still answers the page's dialogs")

        var returned = false
        backgroundView.evaluateJavaScript("window.print(); 'returned'") { _, _ in returned = true }
        try await waitUntil("print() returns at once") { returned }
        XCTAssertTrue(printed.isEmpty && heldCompletions.isEmpty, "no panel")
        XCTAssertEqual(wc.selectedTabID, front.id, "and no tab switch")
    }

    @MainActor func testRepeatedWindowPrintIsThrottledButPrintIsNot() async throws {
        let (wc, space) = try makeWindow()
        let tab = addTab(in: wc, space)
        wc.selectTab(id: tab.id)
        try await load(Self.longPage("Loop"), in: tab)
        let webView = try XCTUnwrap(tab.webView)

        _ = try await webView.evaluateJavaScript("window.print(); 1")
        try await waitForPrints(1)
        _ = try await webView.evaluateJavaScript("window.print(); 2")
        XCTAssertEqual(printed.count, 1, "asked again at once: refused")

        wc.printPage(nil)
        try await waitForPrints(2)

        clock += 1
        _ = try await webView.evaluateJavaScript("window.print(); 3")
        try await waitForPrints(3)
        clock += 1.5
        _ = try await webView.evaluateJavaScript("window.print(); 4")
        XCTAssertEqual(printed.count, 3, "the second in a row waits 2 s")
    }

    @MainActor func testAnIframesPrintPrintsThatFrame() async throws {
        let (wc, space) = try makeWindow()
        let tab = addTab(in: wc, space)
        wc.selectTab(id: tab.id)
        let html = """
        <!doctype html><title>Outer</title><body><p>OUTER-TEXT</p>
        <iframe id=f width=600 height=300 srcdoc="<p>INNER-TEXT</p>"></iframe></body>
        """
        try await load(html, in: tab)
        let webView = try XCTUnwrap(tab.webView)
        try await waitUntil("the iframe loaded") {
            (try? await webView.evaluateJavaScript(
                "document.getElementById('f').contentDocument?.body?.innerText ?? ''") as? String)?
                .contains("INNER") == true
        }

        _ = try await webView.evaluateJavaScript("document.getElementById('f').contentWindow.print(); 1")
        try await waitForPrints(1)

        let text = try pdfText(0).text
        XCTAssertTrue(text.contains("INNER-TEXT"))
        XCTAssertFalse(text.contains("OUTER-TEXT"), "the frame that asked, not the page around it")
    }

    @MainActor func testClosingTheWindowUnderThePanelReleasesThePage() async throws {
        let (wc, space) = try makeWindow()
        let tab = addTab(in: wc, space)
        wc.selectTab(id: tab.id)
        try await load(Self.longPage("Closing"), in: tab)
        let webView = try XCTUnwrap(tab.webView)
        holdCompletions = true

        var returned = false
        webView.evaluateJavaScript("window.print(); 'returned'") { _, _ in returned = true }
        try await waitUntil("the panel is asked for") { heldCompletions.count == 1 }
        wc.window?.close()
        try await waitUntil("print() returns when the window goes") { returned }
        XCTAssertTrue(PagePrinter.scriptThrottle.allows(.init(tabID: tab.id, url: webView.url),
                                                        now: clock + 1), "and the page is not held as in flight")
    }

    @MainActor func testWithAPeekUpThePageBehindCannotOpenAPanel() async throws {
        let (wc, space) = try makeWindow()
        let host = addTab(in: wc, space)
        wc.selectTab(id: host.id)
        try await load(Self.longPage("Covered"), in: host)
        wc.showPeekOverlay(url: URL(string: "https://peeked.example.org/")!)
        let peek = try XCTUnwrap(host.peekTab)
        try await load(Self.longPage("Front"), in: peek, url: "https://peeked.example.org/")

        _ = try await XCTUnwrap(host.webView).evaluateJavaScript("window.print(); 1")
        XCTAssertTrue(printed.isEmpty, "the covered page")
        _ = try await XCTUnwrap(peek.webView).evaluateJavaScript("window.print(); 1")
        try await waitForPrints(1)
        XCTAssertTrue(try pdfText(0).text.contains("Front-FIRST"), "the Peek in front")
        wc.closePeekOverlay()
    }

    @MainActor func testAPanelThatNeverReportsBackStillReleasesThePage() async throws {
        let (wc, space) = try makeWindow()
        let tab = addTab(in: wc, space)
        wc.selectTab(id: tab.id)
        try await load(Self.longPage("Dropped"), in: tab)
        let webView = try XCTUnwrap(tab.webView)
        dropCompletions = true

        let result = try await webView.evaluateJavaScript("window.print(); 'returned'")
        XCTAssertEqual(result as? String, "returned",
                       "WebKit's handler was called (dropping it raises an exception)")
    }
}
