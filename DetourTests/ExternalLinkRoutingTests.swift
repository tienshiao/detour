import XCTest
import AppKit
@testable import Detour

/// TASK-191.2: a link from another app goes through `AppDelegate`'s
/// `application(_:open:)` (or `openExternalURLs(_:sourceApp:)`, which it calls
/// with the Apple Event's sender) to the space a route names, in real windows
/// of the shared store. The rules themselves are `LinkPlacementTests` and
/// `LinkRouteResolverTests`.
///
/// The URLs use `.test` hosts, which never resolve: nothing reaches the network.
nonisolated final class ExternalLinkRoutingTests: XCTestCase {

    private var appDelegate: AppDelegate!
    @MainActor private var store: TabStore { .shared }
    @MainActor private var routes: LinkRouteStore { TabStore.shared.linkRoutes }

    private var windowsBefore: Set<ObjectIdentifier> = []
    private var quickDetoursBefore: Set<ObjectIdentifier> = []
    private var createdSpaceIDs: [UUID] = []
    private var addedRouteIDs: [UUID] = []
    private var previousDefault: LinkRouteTarget = .mostRecentSpace
    private var previousLastActiveSpaceID: UUID?
    private var previousExtensionLastActiveSpaceID: UUID?
    private var defaultFaviconFetch: ((URL, @escaping @Sendable (NSImage?) -> Void) -> Void)!

    private var work: Space!
    private var personal: Space!
    private var other: Space!

    @MainActor override func setUp() async throws {
        try await super.setUp()
        appDelegate = try XCTUnwrap(NSApp.delegate as? AppDelegate)
        windowsBefore = Set(browserWindows().map(ObjectIdentifier.init))
        quickDetoursBefore = Set(QuickDetourWindowController.openControllers.map(ObjectIdentifier.init))
        previousDefault = routes.defaultTarget
        previousLastActiveSpaceID = store.lastActiveSpaceID
        previousExtensionLastActiveSpaceID = ExtensionManager.shared.lastActiveSpaceID
        defaultFaviconFetch = FaviconLoader.shared.fetch
        FaviconLoader.shared.resetForTesting()
        FaviconLoader.shared.fetch = { _, completion in completion(nil) }

        let profileID = try XCTUnwrap(store.nonIncognitoSpaces.first).profileID
        work = addSpace("Work", profileID)
        personal = addSpace("Personal", profileID)
        other = addSpace("Other", profileID)
        route(.domainIs, "work.test", to: .space(work.id))
        route(.domainIs, "personal.test", to: .space(personal.id))
        route(.domainIs, "other.test", to: .space(other.id))
        route(.contains, "secret", to: .privateWindow)
        route(nil, app: "com.tinyspeck.slackmacgap", to: .space(personal.id))
        route(.domainIs, "mail-only.test", app: "com.apple.mail", to: .space(work.id))
        route(.domainIs, "later.test", to: .quarantine)
        route(.domainIs, "quick.test", to: .quickDetour)
        route(nil, app: "com.example.chat", to: .quickDetour)
    }

    @MainActor override func tearDown() async throws {
        for controller in newQuickDetours() {
            controller.closeDisposition = .discard
            controller.close()
        }
        for wc in browserWindows() where !windowsBefore.contains(ObjectIdentifier(wc)) {
            // Windows the code under test opened still autosave the sidebar
            // geometry other windows restore from.
            wc.sidebarSplitView.autosaveName = nil
            wc.window?.close()
        }
        // A link that took today's path may have opened in a window that was
        // there before the test (the test host's own).
        for space in store.spaces where !createdSpaceIDs.contains(space.id) {
            for tab in space.tabs where tab.url?.host?.hasSuffix(".test") == true || LocalFile.isFileURL(tab.url) {
                store.closeTab(id: tab.id, in: space, undoable: false, registersUndo: false)
            }
        }
        // Routes first: a space a route targets cannot be deleted.
        for id in addedRouteIDs { routes.removeRoute(id: id) }
        addedRouteIDs.removeAll()
        routes.setDefaultTarget(previousDefault)
        for id in createdSpaceIDs { store.deleteSpace(id: id) }
        createdSpaceIDs.removeAll()
        store.lastActiveSpaceID = previousLastActiveSpaceID
        ExtensionManager.shared.lastActiveSpaceID = previousExtensionLastActiveSpaceID
        FaviconLoader.shared.fetch = defaultFaviconFetch
        FaviconLoader.shared.resetForTesting()
        try await super.tearDown()
    }

    // MARK: - Fixture

    @MainActor private func addSpace(_ name: String, _ profileID: UUID) -> Space {
        let space = store.addSpace(name: name, emoji: "🛫", colorHex: "007AFF", profileID: profileID)
        createdSpaceIDs.append(space.id)
        return space
    }

    @MainActor private func route(_ kind: LinkRouteMatchKind?, _ pattern: String = "", app: String? = nil,
                       to target: LinkRouteTarget) {
        let added = routes.add(LinkRoute(match: kind.map { LinkRouteMatch(kind: $0, pattern: pattern) },
                                         sourceApp: app, target: target))
        if let added { addedRouteIDs.append(added.id) }
    }

    @MainActor private func browserWindows() -> [BrowserWindowController] {
        NSApp.windows.compactMap { $0.windowController as? BrowserWindowController }.filter { $0.window?.isVisible == true }
    }

    @MainActor private func newBrowserWindows() -> [BrowserWindowController] {
        browserWindows().filter { !windowsBefore.contains(ObjectIdentifier($0)) }
    }

    /// A normal window on `space`, put in front of the others.
    @discardableResult
    @MainActor private func makeWindow(showing space: Space) -> BrowserWindowController {
        let wc = BrowserWindowController(incognito: false)
        wc.sidebarSplitView.autosaveName = nil
        wc.setActiveSpace(id: space.id, selectTab: false)
        wc.showWindow(nil)
        appDelegate.registerWindowController(wc)
        return wc
    }

    @MainActor private func url(_ s: String) -> URL { URL(string: s)! }

    @MainActor private func newQuickDetours() -> [QuickDetourWindowController] {
        QuickDetourWindowController.openControllers.filter { !quickDetoursBefore.contains(ObjectIdentifier($0)) }
    }

    @MainActor private func tabAnywhere(_ url: URL) -> BrowserTab? {
        store.spaces.lazy.flatMap(\.tabs).first { $0.url == url }
    }

    @MainActor private func tab(_ url: URL, in space: Space) -> BrowserTab? {
        space.tabs.first { $0.url == url }
    }

    @MainActor private func frontBrowserWindow() -> BrowserWindowController? {
        NSApp.browserWindowControllersFrontToBack.first
    }

    // MARK: - A space shown by a window

    @MainActor func testARoutedLinkOpensInTheWindowShowingItsSpaceAndBringsItForward() throws {
        let workWindow = makeWindow(showing: work)
        let personalWindow = makeWindow(showing: personal)   // in front
        XCTAssertTrue(frontBrowserWindow() === personalWindow)

        let link = url("https://app.work.test/inbox")
        appDelegate.application(NSApp, open: [link])

        let opened = try XCTUnwrap(tab(link, in: work), "the link opens in Work")
        XCTAssertEqual(workWindow.activeSpaceID, work.id)
        XCTAssertEqual(workWindow.selectedTabID, opened.id)
        XCTAssertEqual(personalWindow.activeSpaceID, personal.id, "the other window is left alone")
        XCTAssertTrue(frontBrowserWindow() === workWindow, "the window showing Work comes forward")
        XCTAssertEqual(newBrowserWindows().count, 2, "no window is opened")
    }

    @MainActor func testASpaceShownBySeveralWindowsOpensInTheMostRecentOfThem() throws {
        let older = makeWindow(showing: work)
        let recent = makeWindow(showing: work)
        let front = makeWindow(showing: personal)
        _ = (older, front)

        let link = url("https://work.test/a")
        appDelegate.application(NSApp, open: [link])

        let opened = try XCTUnwrap(tab(link, in: work))
        XCTAssertEqual(recent.selectedTabID, opened.id)
        XCTAssertTrue(frontBrowserWindow() === recent)
    }

    // MARK: - A closed window (TASK-314)

    /// A closed window something still holds (here the test) stays in
    /// `NSApp.orderedWindows`. A link to the space it last showed used to pick
    /// it and show it again, off the store's observers, so its sidebar never
    /// heard of a title change or a close again.
    @MainActor func testALinkNeverShowsAClosedWindowAgain() throws {
        let closed = makeWindow(showing: work)
        let open = makeWindow(showing: personal)
        closed.window?.close()
        XCTAssertTrue(NSApp.orderedWindows.contains { $0 === closed.window },
                      "precondition: AppKit still lists the closed window")

        let link = url("https://work.test/after-close")
        appDelegate.application(NSApp, open: [link])

        let opened = try XCTUnwrap(tab(link, in: work), "the link opens in Work")
        XCTAssertEqual(closed.window?.isVisible, false, "the closed window stays closed")
        XCTAssertEqual(open.activeSpaceID, work.id, "the open window switches to Work instead")
        XCTAssertEqual(open.selectedTabID, opened.id)
        XCTAssertTrue(frontBrowserWindow() === open)
    }

    /// Every list of browser windows leaves a closed one out: the placement's
    /// and the extensions'.
    @MainActor func testAClosedWindowIsListedNowhere() throws {
        let open = makeWindow(showing: personal)
        let closed = makeWindow(showing: work)   // in front, then closed
        closed.window?.close()
        XCTAssertTrue(NSApp.windows.contains { $0 === closed.window },
                      "precondition: AppKit still lists the closed window")

        let frontToBack = NSApp.browserWindowControllersFrontToBack
        XCTAssertFalse(frontToBack.contains { $0 === closed })
        XCTAssertTrue(frontToBack.contains { $0 === open })
        XCTAssertFalse(extensionBrowserWindows().contains { $0 === closed })
        XCTAssertTrue(extensionBrowserWindows().contains { $0 === open })
        XCTAssertFalse(extensionListedWindows().contains { $0 === closed })
        XCTAssertTrue(extensionListedWindows().contains { $0 === open })
    }

    /// AppDelegate's registry owns the window controllers and `hasClosed` says
    /// which windows are open. Closing must leave the two in agreement: the
    /// closed controller is flagged and no longer registered, which
    /// `observeWindowClose` asserts once the registry has dropped it.
    @MainActor func testClosingAWindowLeavesTheRegistryAndTheFlagInAgreement() throws {
        let open = makeWindow(showing: personal)
        let closed = makeWindow(showing: work)
        XCTAssertTrue(appDelegate.windowControllers.contains { $0 === closed }, "precondition: registered")

        closed.window?.close()

        XCTAssertTrue(closed.hasClosed)
        XCTAssertFalse(appDelegate.windowControllers.contains { $0 === closed }, "a closed window leaves the registry")
        XCTAssertTrue(appDelegate.windowControllers.allSatisfy { !$0.hasClosed }, "no closed window is still registered")
        XCTAssertFalse(open.hasClosed)
        XCTAssertTrue(appDelegate.windowControllers.contains { $0 === open })
    }

    // MARK: - A space no window shows

    @MainActor func testASpaceShownByNoWindowSwitchesTheMostRecentNormalWindow() throws {
        let back = makeWindow(showing: work)
        let front = makeWindow(showing: personal)

        let link = url("https://other.test/page")
        appDelegate.application(NSApp, open: [link])

        let opened = try XCTUnwrap(tab(link, in: other))
        XCTAssertEqual(front.activeSpaceID, other.id, "the most recent window switches to Other")
        XCTAssertEqual(front.selectedTabID, opened.id)
        XCTAssertEqual(back.activeSpaceID, work.id)
        XCTAssertTrue(frontBrowserWindow() === front)
        XCTAssertEqual(newBrowserWindows().count, 2, "no window is opened")
    }

    @MainActor func testAPrivateWindowInFrontIsNotSwitchedToANormalSpace() throws {
        let normal = makeWindow(showing: work)
        let privateWC = BrowserWindowController(incognito: true)
        privateWC.sidebarSplitView.autosaveName = nil
        privateWC.showWindow(nil)
        appDelegate.registerWindowController(privateWC)
        let privateSpaceID = privateWC.activeSpaceID

        let link = url("https://other.test/x")
        appDelegate.application(NSApp, open: [link])

        XCTAssertNotNil(tab(link, in: other))
        XCTAssertEqual(normal.activeSpaceID, other.id)
        XCTAssertEqual(privateWC.activeSpaceID, privateSpaceID)
        XCTAssertTrue(frontBrowserWindow() === normal)
    }

    // MARK: - Private window

    @MainActor func testAPrivateRouteOpensANewPrivateWindowThenReusesIt() throws {
        makeWindow(showing: work)
        let first = url("https://secret.test/1")
        appDelegate.application(NSApp, open: [first])

        let privateWindows = newBrowserWindows().filter(\.isIncognito)
        XCTAssertEqual(privateWindows.count, 1, "a new Private window")
        let privateWC = try XCTUnwrap(privateWindows.first)
        let privateSpace = try XCTUnwrap(privateWC.activeSpace)
        XCTAssertTrue(privateSpace.isIncognito)
        let firstTab = try XCTUnwrap(tab(first, in: privateSpace))
        XCTAssertEqual(privateWC.selectedTabID, firstTab.id)
        XCTAssertNil(tab(first, in: work))

        // Another normal window in front: the next Private link still goes to
        // the Private window, as a tab.
        makeWindow(showing: personal)
        let second = url("https://secret.test/2")
        appDelegate.application(NSApp, open: [second])
        XCTAssertEqual(newBrowserWindows().filter(\.isIncognito).count, 1)
        let secondTab = try XCTUnwrap(tab(second, in: privateSpace))
        XCTAssertEqual(privateWC.selectedTabID, secondTab.id)
        XCTAssertTrue(frontBrowserWindow() === privateWC)
    }

    // MARK: - The source app

    @MainActor func testASourceAppRouteMatchesLinksFromThatAppOnly() throws {
        let workWindow = makeWindow(showing: work)
        let personalWindow = makeWindow(showing: personal)
        workWindow.window?.makeKeyAndOrderFront(nil)

        let fromSlack = url("https://anything.test/from-slack")
        appDelegate.openExternalURLs([fromSlack], sourceApp: "com.tinyspeck.slackmacgap")
        let opened = try XCTUnwrap(tab(fromSlack, in: personal), "everything from Slack goes to Personal")
        XCTAssertEqual(personalWindow.selectedTabID, opened.id)

        // A route for links from Mail ignores the same URL from elsewhere.
        let mailLink = url("https://mail-only.test/x")
        appDelegate.openExternalURLs([mailLink], sourceApp: "com.tinyspeck.slackmacgap")
        XCTAssertNil(tab(mailLink, in: work), "from Slack, the Mail-only route does not apply")
        XCTAssertNotNil(tab(mailLink, in: personal), "the Slack route does")

        let fromMail = url("https://mail-only.test/y")
        appDelegate.openExternalURLs([fromMail], sourceApp: "com.apple.mail")
        XCTAssertNotNil(tab(fromMail, in: work))
        XCTAssertTrue(frontBrowserWindow() === workWindow)
    }

    @MainActor func testWithoutASenderNoSourceAppRouteMatches() throws {
        makeWindow(showing: personal)
        let link = url("https://mail-only.test/z")
        let expectation = todaysBehaviour()
        appDelegate.application(NSApp, open: [link])   // no current Apple Event: no sender
        XCTAssertNil(tab(link, in: work))
        try expectation.verify(link, in: self)
    }

    // MARK: - The link that launched Detour (TASK-304)

    @MainActor func testALaunchLinkWithNoKnownSenderOpensInQuarantine() throws {
        route(nil, app: "com.apple.mail", to: .quarantine)
        makeWindow(showing: work)
        let link = url("https://unrouted.test/launch")
        appDelegate.openExternalURLs([link], sourceApp: nil, launchedDetour: true)
        let quarantine = try XCTUnwrap(newQuickDetours().first, "fail closed: the Mail route cannot be ruled out")
        XCTAssertTrue(quarantine.isQuarantine)
        XCTAssertEqual(quarantine.tab?.url, link)
        XCTAssertNil(tabAnywhere(link), "no tab in a space")
    }

    @MainActor func testALaunchLinkWithNoKnownSenderSkipsAQuarantineRouteThatCannotMatch() throws {
        // The fixture's only Quarantine route is URL-only (later.test): it
        // does not match this link whatever the sender.
        makeWindow(showing: work)
        let link = url("https://unrouted.test/launch-unmatched")
        appDelegate.openExternalURLs([link], sourceApp: nil, launchedDetour: true)
        XCTAssertNotNil(tab(link, in: work), "the Default: the most recent space")
        XCTAssertEqual(newQuickDetours().count, 0)
    }

    @MainActor func testALaunchLinkFromAKnownAppFollowsItsRoute() throws {
        makeWindow(showing: work)
        let personalWindow = makeWindow(showing: personal)
        let link = url("https://anything.test/launch-from-slack")
        appDelegate.openExternalURLs([link], sourceApp: "com.tinyspeck.slackmacgap", launchedDetour: true)
        let opened = try XCTUnwrap(tab(link, in: personal), "the Slack route matches the link that launched Detour")
        XCTAssertEqual(personalWindow.selectedTabID, opened.id)
        XCTAssertEqual(newQuickDetours().count, 0)
    }

    /// Get URL events reach Detour's own handler; one while Detour runs, with
    /// no known sender, is routed as before (not failed closed).
    @MainActor func testAGetURLEventWhileRunningIsRoutedEachURLOnItsOwn() throws {
        makeWindow(showing: work)
        makeWindow(showing: personal)
        let list = NSAppleEventDescriptor.list()
        let links = [url("https://work.test/event"), url("https://personal.test/event")]
        for (i, link) in links.enumerated() { list.insert(NSAppleEventDescriptor(string: link.absoluteString), at: i + 1) }
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kInternetEventClass), eventID: AEEventID(kAEGetURL),
                                           targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(list, forKeyword: keyDirectObject)
        appDelegate.handleGetURLEvent(event, withReplyEvent: NSAppleEventDescriptor.null())
        XCTAssertNotNil(tab(links[0], in: work))
        XCTAssertNotNil(tab(links[1], in: personal))

        let unrouted = url("https://unrouted.test/event")
        let expectation = todaysBehaviour()
        let single = NSAppleEventDescriptor(eventClass: AEEventClass(kInternetEventClass), eventID: AEEventID(kAEGetURL),
                                            targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                            transactionID: AETransactionID(kAnyTransactionID))
        single.setParam(NSAppleEventDescriptor(string: unrouted.absoluteString), forKeyword: keyDirectObject)
        appDelegate.handleGetURLEvent(single, withReplyEvent: NSAppleEventDescriptor.null())
        XCTAssertEqual(newQuickDetours().count, 0, "Detour is running: not a launch link")
        try expectation.verify(unrouted, in: self)
    }

    // MARK: - Local files (TASK-421)

    /// A file in the temporary directory, removed with the test's spaces.
    @MainActor private func localFile(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ExtLinkFile-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent(name)
        try Data("<html><head><title>\(name)</title></head><body>local</body></html>".utf8).write(to: file)
        return file
    }

    /// An Open Documents event naming a local file opens it, placed by the
    /// Default like a link with no route of its own (a file has no host), and
    /// the tab loads it: the placement's load is the trusted one.
    @MainActor func testADocumentFromAnotherAppOpensTheFileWhereTheDefaultSendsIt() async throws {
        routes.setDefaultTarget(.space(personal.id))
        makeWindow(showing: work)
        let personalWindow = makeWindow(showing: personal)
        let file = try localFile("opened.html")

        appDelegate.application(NSApp, open: [file])
        let opened = try XCTUnwrap(tab(file, in: personal), "\(personal.tabs.map(\.url))")
        XCTAssertEqual(personalWindow.selectedTabID, opened.id)
        XCTAssertNil(tab(file, in: work))
        try await waitUntil("the file to load") { opened.webView?.url == file && opened.webView?.isLoading == false }
    }

    /// Routes match web pages only (`isRoutableURL`): even a From app route
    /// naming the sender does not take a document from it; the Default does.
    @MainActor func testADocumentSkipsRoutesEvenFromTheirApp() throws {
        route(nil, app: "com.apple.finder", to: .space(work.id))
        routes.setDefaultTarget(.space(personal.id))
        makeWindow(showing: work)
        makeWindow(showing: personal)
        let file = try localFile("from-finder.html")

        appDelegate.openExternalURLs([file], sourceApp: "com.apple.finder", allowingLocalFiles: true)
        XCTAssertNil(tab(file, in: work))
        XCTAssertNotNil(tab(file, in: personal))
    }

    /// Only a document may be a file: a Get URL event naming one, or links
    /// handed over without `allowingLocalFiles`, open nothing.
    @MainActor func testAGetURLEventNamingAFileIsIgnored() throws {
        makeWindow(showing: work)
        let file = try localFile("get-url.html")
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kInternetEventClass), eventID: AEEventID(kAEGetURL),
                                           targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        event.setParam(NSAppleEventDescriptor(string: file.absoluteString), forKeyword: keyDirectObject)
        let tabsBefore = store.spaces.reduce(0) { $0 + $1.tabs.count }

        appDelegate.handleGetURLEvent(event, withReplyEvent: NSAppleEventDescriptor.null())
        appDelegate.openExternalURLs([file], sourceApp: nil)

        XCTAssertNil(tabAnywhere(file))
        XCTAssertEqual(store.spaces.reduce(0) { $0 + $1.tabs.count }, tabsBefore, "no tab opened, not even a blank one")
        XCTAssertEqual(newQuickDetours().count, 0)
    }

    // MARK: - Unmatched links and Most Recent Space

    @MainActor func testAnUnmatchedLinkGoesToTheDefaultSpace() throws {
        routes.setDefaultTarget(.space(personal.id))
        makeWindow(showing: work)
        let personalWindow = makeWindow(showing: personal)
        makeWindow(showing: other)

        let link = url("https://unrouted.test/")
        appDelegate.application(NSApp, open: [link])
        let opened = try XCTUnwrap(tab(link, in: personal))
        XCTAssertEqual(personalWindow.selectedTabID, opened.id)
        XCTAssertTrue(frontBrowserWindow() === personalWindow)
    }

    @MainActor func testAnUnmatchedLinkWithTheMostRecentSpaceDefaultBehavesAsBefore() throws {
        makeWindow(showing: work)
        makeWindow(showing: personal)
        let link = url("https://unrouted.test/most-recent")
        let expectation = todaysBehaviour()
        appDelegate.application(NSApp, open: [link])
        try expectation.verify(link, in: self)
    }

    // MARK: - Quarantine (TASK-194)

    @MainActor func testAQuarantineRouteOpensAQuarantineWindow() throws {
        let workWindow = makeWindow(showing: work)
        let link = url("https://app.later.test/look")

        appDelegate.application(NSApp, open: [link])

        let quarantine = try XCTUnwrap(newQuickDetours().first, "a new quarantine window")
        XCTAssertEqual(newQuickDetours().count, 1)
        XCTAssertTrue(quarantine.isQuarantine)
        XCTAssertEqual(quarantine.tab?.url, link)
        XCTAssertTrue(quarantine.profile.isIncognito, "on the Private profile's rules and extensions")
        XCTAssertFalse(quarantine.tab?.webView?.configuration.websiteDataStore === quarantine.profile.dataStore,
                       "with a store of its own")
        XCTAssertEqual(quarantine.sourceSpaceID, work.id, "Open in names the space in front")
        XCTAssertNil(tabAnywhere(link), "no tab in any space")
        XCTAssertTrue(newBrowserWindows().allSatisfy { $0 === workWindow })
    }

    @MainActor func testAQuarantineDefaultTakesUnmatchedLinks() throws {
        makeWindow(showing: work)
        XCTAssertTrue(routes.setDefaultTarget(.quarantine))
        let link = url("https://unrouted.test/default")

        appDelegate.application(NSApp, open: [link])

        let quarantine = try XCTUnwrap(newQuickDetours().first)
        XCTAssertTrue(quarantine.isQuarantine)
        XCTAssertEqual(quarantine.tab?.url, link)
        XCTAssertNil(tabAnywhere(link))

        appDelegate.application(NSApp, open: [url("https://work.test/still-routed")])
        XCTAssertNotNil(tab(url("https://work.test/still-routed"), in: work), "routes still send trusted sites to their space")
        XCTAssertEqual(newQuickDetours().count, 1)
    }

    @MainActor func testAQuarantinedLinkLosesItsTrackingParameters() throws {
        makeWindow(showing: work)
        let link = url("https://later.test/article?id=7&utm_source=newsletter&gclid=abc")

        appDelegate.application(NSApp, open: [link])

        let quarantine = try XCTUnwrap(newQuickDetours().first)
        XCTAssertEqual(quarantine.tab?.url, url("https://later.test/article?id=7"))
        XCTAssertEqual(quarantine.quarantine?.originalURL, link, "the window still knows the link as it came")
    }

    @MainActor func testEachQuarantinedLinkGetsItsOwnWindowAndStore() throws {
        makeWindow(showing: work)
        appDelegate.application(NSApp, open: [url("https://later.test/1"), url("https://later.test/2")])

        let opened = newQuickDetours()
        XCTAssertEqual(opened.count, 2)
        // No subscripts: a failure here must not crash the test host.
        let first = try XCTUnwrap(opened.first)
        let last = try XCTUnwrap(opened.last)
        XCTAssertFalse(first.tab?.webView?.configuration.websiteDataStore
                       === last.tab?.webView?.configuration.websiteDataStore)
    }

    // MARK: - Quick Detour (TASK-193.5)

    @MainActor func testAQuickDetourRouteOpensAQuickDetourOnTheFrontWindowsProfile() throws {
        let workWindow = makeWindow(showing: work)
        let link = url("https://app.quick.test/lookup")

        appDelegate.application(NSApp, open: [link])

        let quick = try XCTUnwrap(newQuickDetours().first, "a new Quick Detour window")
        XCTAssertEqual(newQuickDetours().count, 1)
        XCTAssertEqual(quick.tab?.url, link)
        XCTAssertTrue(quick.profile === work.profile, "the front window's profile")
        XCTAssertEqual(quick.sourceSpaceID, work.id, "Open in names the space in front")
        XCTAssertNil(tabAnywhere(link), "no tab in any space: not the Most Recent Space fallback")
        XCTAssertTrue(newBrowserWindows().allSatisfy { $0 === workWindow })
    }

    @MainActor func testLinksFromOneAppOpenInQuickDetour() throws {
        // "Links from Slack open in Quick Detour": an app-only route.
        makeWindow(showing: work)
        let link = url("https://anything.test/from-chat")

        appDelegate.openExternalURLs([link], sourceApp: "com.example.chat")
        let quick = try XCTUnwrap(newQuickDetours().first)
        XCTAssertEqual(quick.tab?.url, link)

        let other = url("https://anything.test/from-mail")
        let expectation = todaysBehaviour()
        appDelegate.openExternalURLs([other], sourceApp: "com.apple.mail")
        try expectation.verify(other, in: self)
        XCTAssertEqual(newQuickDetours().count, 1, "another app's link follows the Default")
    }

    @MainActor func testAQuickDetourDefaultTakesUnmatchedLinks() throws {
        makeWindow(showing: work)
        XCTAssertTrue(routes.setDefaultTarget(.quickDetour))
        let link = url("https://unrouted.test/default")

        appDelegate.application(NSApp, open: [link])

        XCTAssertEqual(newQuickDetours().first?.tab?.url, link)
        XCTAssertNil(tabAnywhere(link))
    }

    @MainActor func testWithAPrivateWindowInFrontTheQuickDetourIsNotPrivate() throws {
        makeWindow(showing: work)
        let privateWindow = BrowserWindowController(incognito: true)
        privateWindow.sidebarSplitView.autosaveName = nil
        privateWindow.showWindow(nil)
        appDelegate.registerWindowController(privateWindow)
        XCTAssertTrue(frontBrowserWindow() === privateWindow)

        appDelegate.application(NSApp, open: [url("https://quick.test/private-front")])

        let quick = try XCTUnwrap(newQuickDetours().first)
        XCTAssertFalse(quick.profile.isIncognito, "only a Private route takes a link from another app into Private")
        XCTAssertTrue(quick.profile === work.profile)
    }

    /// What a link from another app did before routes: a tab in the key
    /// browser window's active space, else a new window. Captured before the
    /// open, checked after.
    @MainActor private struct TodaysBehaviour {
        let keyWindow: BrowserWindowController?
        let keySpace: Space?
        let windowsBefore: Set<ObjectIdentifier>

        @MainActor
        func verify(_ link: URL, in test: ExternalLinkRoutingTests) throws {
            if let keyWindow, let keySpace {
                let opened = try XCTUnwrap(keySpace.tabs.first { $0.url == link }, "a tab in the key window's space")
                XCTAssertEqual(keyWindow.selectedTabID, opened.id)
            } else {
                let created = test.browserWindows().filter { !windowsBefore.contains(ObjectIdentifier($0)) }
                XCTAssertEqual(created.count, 1, "no key browser window: a new window")
                let window = try XCTUnwrap(created.first)
                XCTAssertFalse(window.isIncognito)
                let space = try XCTUnwrap(window.activeSpace)
                XCTAssertEqual(window.selectedTabID, space.tabs.first { $0.url == link }?.id)
            }
        }
    }

    @MainActor private func todaysBehaviour() -> TodaysBehaviour {
        let key = NSApp.keyWindow?.windowController as? BrowserWindowController
        return TodaysBehaviour(keyWindow: key, keySpace: key?.activeSpace,
                               windowsBefore: Set(browserWindows().map(ObjectIdentifier.init)))
    }

    // MARK: - Several URLs

    @MainActor func testEachURLOfAMultiURLOpenRoutesOnItsOwn() throws {
        let workWindow = makeWindow(showing: work)
        let personalWindow = makeWindow(showing: personal)

        let links = [url("https://work.test/1"), url("https://personal.test/1"),
                     url("https://work.test/2"), url("https://secret.test/3")]
        appDelegate.application(NSApp, open: links)

        XCTAssertNotNil(tab(links[0], in: work))
        XCTAssertNotNil(tab(links[1], in: personal))
        let second = try XCTUnwrap(tab(links[2], in: work))
        XCTAssertEqual(workWindow.selectedTabID, second.id)
        XCTAssertEqual(personalWindow.selectedTabID, tab(links[1], in: personal)?.id)
        let privateWC = try XCTUnwrap(newBrowserWindows().first(where: \.isIncognito))
        XCTAssertNotNil(privateWC.activeSpace.flatMap { tab(links[3], in: $0) })
        XCTAssertTrue(frontBrowserWindow() === privateWC, "the last link's window is in front")
    }

    @MainActor func testTwoLinksToAnUnshownSpaceUseOneWindowSwitch() throws {
        let front = makeWindow(showing: work)
        let links = [url("https://other.test/1"), url("https://other.test/2")]
        appDelegate.application(NSApp, open: links)
        XCTAssertEqual(front.activeSpaceID, other.id)
        XCTAssertNotNil(tab(links[0], in: other))
        XCTAssertNotNil(tab(links[1], in: other))
        XCTAssertEqual(newBrowserWindows().count, 1)
    }

    /// A local file is a document Detour opens (TASK-421,
    /// `testADocumentFromAnotherAppOpensTheFileWhereTheDefaultSendsIt`); other
    /// non-web URLs are not.
    @MainActor func testNonWebURLsAreIgnored() {
        let before = Set(store.spaces.flatMap(\.tabs).map(\.id))
        appDelegate.application(NSApp, open: [url("detour://history"), url("data:text/html,x")])
        XCTAssertEqual(Set(store.spaces.flatMap(\.tabs).map(\.id)), before)
    }
}
