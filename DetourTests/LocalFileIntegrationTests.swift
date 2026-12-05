import XCTest
import WebKit
@testable import Detour

/// Local files against real `WKWebView`s (TASK-421).
///
/// `LocalFileNavigationPolicyTests` pins the pure rule; this suite checks the
/// wiring around it when a file actually loads: that a load the user asked for
/// renders the page with an image from outside its folder (the reported page's
/// case, and the user's choice of whole-disk read access), that every other
/// way in — plain `load(_:)`, a web page's navigation or link — is refused,
/// that a file page's own link works while its script still cannot read other
/// files, and that the tab keeps its file across sleep, relaunch and a failure.
///
/// Tabs are built as production builds them (`TabStore.addTab` with a space's
/// configuration), so the tab's own navigation delegate — the one an unclaimed
/// web view has — applies the policy. The windows' delegates share
/// `BrowserTab.authorizesNavigation`, and are checked at runtime.
nonisolated final class LocalFileIntegrationTests: XCTestCase {

    private let webURL = URL(string: "https://example.invalid/page")!

    private var root: URL!
    private var indexURL: URL!
    private var secondURL: URL!
    private var imageURL: URL!
    private var sharedProfiles: [Profile] = []
    private var sharedSpaceIDs: [UUID] = []
    private var createdTabs: [BrowserTab] = []

    @MainActor override func setUp() async throws {
        try await super.setUp()
        let fm = FileManager.default
        root = fm.temporaryDirectory.appendingPathComponent("LocalFile-\(UUID().uuidString)", isDirectory: true)
        let pages = root.appendingPathComponent("pages", isDirectory: true)
        // The image lives outside the page's folder, named by an absolute URL.
        let assets = root.appendingPathComponent("assets", isDirectory: true)
        try fm.createDirectory(at: pages, withIntermediateDirectories: true)
        try fm.createDirectory(at: assets, withIntermediateDirectories: true)
        imageURL = assets.appendingPathComponent("pic.png")
        try Self.pngData().write(to: imageURL)
        indexURL = pages.appendingPathComponent("index.html")
        secondURL = pages.appendingPathComponent("second.html")
        try Data("""
            <html><head><title>Index</title></head><body>
            <img id="img" src="\(imageURL.absoluteString)">
            <a id="link" href="second.html">second</a>
            </body></html>
            """.utf8).write(to: indexURL)
        try Data("<html><head><title>Second</title></head><body>secret</body></html>".utf8).write(to: secondURL)
    }

    @MainActor override func tearDown() async throws {
        for tab in createdTabs { tab.teardown() }
        createdTabs.removeAll()
        for id in sharedSpaceIDs {
            guard let space = TabStore.shared.space(withID: id) else { continue }
            for tab in space.tabs + space.pinnedTabs { tab.teardown() }
            TabStore.shared.forceRemoveSpace(id: id)
        }
        sharedSpaceIDs.removeAll()
        TabStore.shared.undoManager.removeAllActions()
        for profile in sharedProfiles { TabStore.shared.forceRemoveProfile(id: profile.id) }
        sharedProfiles.removeAll()
        if let root { try? FileManager.default.removeItem(at: root) }
        try await super.tearDown()
    }

    // MARK: - Fixtures

    private static func pngData() throws -> Data {
        let rep = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        return try XCTUnwrap(rep.representation(using: .png, properties: [:]))
    }

    @MainActor private func makeSpace(_ name: String) -> Space {
        let profile = TabStore.shared.addProfile(name: "Local File \(name)")
        sharedProfiles.append(profile)
        let space = TabStore.shared.addSpace(name: "Local File \(name)", emoji: "📄",
                                             colorHex: "007AFF", profileID: profile.id)
        sharedSpaceIDs.append(space.id)
        TabStore.shared.undoManager.removeAllActions()
        return space
    }

    @MainActor private func makeTab(in space: Space) -> BrowserTab {
        let tab = TabStore.shared.addTab(in: space)
        tab.webView?.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        createdTabs.append(tab)
        return tab
    }

    /// Polls rather than installing a `NavigationWaiter`, which would replace
    /// the tab's delegate and with it the policy under test.
    @MainActor private func waitForPage(_ tab: BrowserTab, titled title: String) async throws {
        try await waitUntil("the page titled \(title)") {
            guard let webView = tab.webView, !webView.isLoading else { return false }
            return (try? await webView.evaluateJavaScript("document.title") as? String) == title
        }
    }

    @MainActor private func loadWebPage(_ tab: BrowserTab, html: String) async throws {
        try await loadHTMLStringAndWait(try XCTUnwrap(tab.webView), html: html, baseURL: webURL)
    }

    // MARK: - The user's load

    @MainActor func testAnArmedLoadRendersTheFileAndAnImageOutsideItsFolder() async throws {
        let tab = makeTab(in: makeSpace("Armed"))
        tab.load(indexURL, typed: true, allowingLocalFile: true)
        XCTAssertEqual(tab.armedLocalFileURL, indexURL)
        try await waitForPage(tab, titled: "Index")

        XCTAssertEqual(tab.url, indexURL)
        XCTAssertNil(tab.armedLocalFileURL, "the arming is spent by the load it let through")
        let webView = try XCTUnwrap(tab.webView)
        try await waitUntil("the image from another folder to load") {
            (try? await webView.evaluateJavaScript(
                "document.getElementById('img').complete && document.getElementById('img').naturalWidth") as? Int) == 4
        }
    }

    // MARK: - Every other way in

    /// `load(_:)` — the entry point extensions, page-opened tabs and other
    /// callers share — refuses the scheme outright.
    @MainActor func testPlainLoadRefusesAFile() async throws {
        let tab = makeTab(in: makeSpace("Unarmed"))
        try await loadWebPage(tab, html: "<html><head><title>Web</title></head><body>web</body></html>")
        let webView = try XCTUnwrap(tab.webView)

        tab.load(indexURL)
        try await Task.sleep(nanoseconds: 500_000_000)

        XCTAssertNil(tab.armedLocalFileURL)
        XCTAssertEqual(tab.url, webURL, "the tab's URL is untouched")
        XCTAssertEqual(webView.url, webURL)
    }

    @MainActor func testAWebPageCannotNavigateToAFile() async throws {
        let tab = makeTab(in: makeSpace("Navigate"))
        try await loadWebPage(tab, html: "<html><body><a id='link' href='\(secondURL.absoluteString)'>go</a></body></html>")
        let webView = try XCTUnwrap(tab.webView)

        _ = try? await webView.callAsyncJavaScript(
            "document.getElementById('link').click(); location.href = file; return null;",
            arguments: ["file": secondURL.absoluteString], contentWorld: .page)
        try await Task.sleep(nanoseconds: 700_000_000)

        XCTAssertEqual(webView.url, webURL, "the web view stayed on the web page")
        let title = try await webView.evaluateJavaScript("document.title") as? String
        XCTAssertNotEqual(title, "Second")
        XCTAssertEqual(tab.url, webURL)
    }

    // MARK: - A file page's own navigations

    @MainActor func testAFilePageLinkOpensAnotherFile() async throws {
        let tab = makeTab(in: makeSpace("Link"))
        tab.load(indexURL, allowingLocalFile: true)
        try await waitForPage(tab, titled: "Index")

        _ = try await tab.webView?.evaluateJavaScript("document.getElementById('link').click(); null")
        try await waitForPage(tab, titled: "Second")
        XCTAssertEqual(tab.url?.standardizedFileURL, secondURL.standardizedFileURL)
    }

    /// The whole-disk read access is for the page's subresources: its script
    /// still cannot read another file (WebKit's file-origin rule).
    @MainActor func testAFilePagesScriptCannotReadOtherFiles() async throws {
        let tab = makeTab(in: makeSpace("Fetch"))
        tab.load(indexURL, allowingLocalFile: true)
        try await waitForPage(tab, titled: "Index")
        let webView = try XCTUnwrap(tab.webView)

        let read = try await webView.callAsyncJavaScript("""
            const results = [];
            try { results.push(await (await fetch(file)).text()); } catch (e) { results.push('fetch refused'); }
            results.push(await new Promise((resolve) => {
                const xhr = new XMLHttpRequest();
                try {
                    xhr.open('GET', file);
                    xhr.onload = () => resolve(xhr.responseText);
                    xhr.onerror = () => resolve('xhr refused');
                    xhr.send();
                } catch (e) { resolve('xhr refused'); }
            }));
            return results.join('|');
            """, arguments: ["file": secondURL.absoluteString], contentWorld: .page) as? String
        XCTAssertFalse(read?.contains("secret") ?? true, "\(String(describing: read))")
    }

    // MARK: - Lifecycle

    @MainActor func testAFileTabSurvivesSleepAndWake() async throws {
        let tab = makeTab(in: makeSpace("Wake"))
        tab.load(indexURL, allowingLocalFile: true)
        try await waitForPage(tab, titled: "Index")

        tab.sleep()
        XCTAssertNil(tab.webView)
        XCTAssertEqual(tab.url, indexURL, "which is what the session database persists")

        tab.wake()
        tab.webView?.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        try await waitForPage(tab, titled: "Index")
        XCTAssertEqual(tab.webView?.url, indexURL)
    }

    /// Relaunch: the tab is rebuilt asleep from its persisted URL, with no
    /// session to restore, and the wake's plain load is armed.
    @MainActor func testARestoredFileTabLoadsOnWake() async throws {
        let space = makeSpace("Restore")
        let restored = BrowserTab(id: UUID(), title: "Index", url: indexURL, faviconURL: nil,
                                  cachedInteractionState: nil, spaceID: space.id)
        createdTabs.append(restored)
        space.tabs.append(restored)

        restored.wake()
        restored.webView?.frame = NSRect(x: 0, y: 0, width: 900, height: 700)
        try await waitForPage(restored, titled: "Index")
        XCTAssertEqual(restored.webView?.url, indexURL)
        XCTAssertNil(restored.armedLocalFileURL)
    }

    /// A missing file shows the error page, and Reload retries the file —
    /// which is there by then.
    @MainActor func testAMissingFileShowsTheErrorPageAndReloadRetriesIt() async throws {
        let tab = makeTab(in: makeSpace("Missing"))
        let missing = root.appendingPathComponent("pages/later.html")
        tab.load(missing, allowingLocalFile: true)
        try await waitUntil("the error page") {
            tab.webView?.url?.scheme == ErrorPage.scheme && tab.webView?.isLoading == false
        }
        XCTAssertEqual(tab.url, missing)

        try Data("<html><head><title>Later</title></head></html>".utf8).write(to: missing)
        tab.reload()
        try await waitForPage(tab, titled: "Later")
        XCTAssertEqual(tab.webView?.url, missing)
    }
}
