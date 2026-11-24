import XCTest
import GRDB
import UniformTypeIdentifiers
@testable import Detour

/// The Downloads popover's file-type icons and their drags (TASK-418): which
/// icon a row shows and whether it drags its file, the press that is a click
/// or a drag, and that only a click opens the file. Nothing here opens a file,
/// reveals one in Finder or starts a real drag session: the popover's file
/// actions and the icon's drag start are injected.
nonisolated final class DownloadProxyIconTests: XCTestCase {

    private static let file = URL(fileURLWithPath: "/tmp/Downloads/report.pdf")

    /// Records which files a rule asked about.
    @MainActor private final class Disk {
        var existing: Set<URL>
        private(set) var asked: [URL] = []
        init(_ existing: Set<URL> = []) { self.existing = existing }
        func exists(_ url: URL) -> Bool {
            asked.append(url)
            return existing.contains(url)
        }
    }

    @MainActor private func resolve(_ state: DownloadItem.State, filename: String = "report.pdf",
                                    destination: URL? = DownloadProxyIconTests.file,
                                    disk: Disk) -> DownloadProxyIcon {
        DownloadProxyIcon.resolve(state: state, filename: filename, destinationURL: destination,
                                  fileExists: disk.exists)
    }

    // MARK: - Which icon, and whether it drags

    @MainActor func testACompletedDownloadWhoseFileIsThereShowsItsFinderIconAndDrags() {
        let disk = Disk([Self.file])
        let icon = resolve(.completed, disk: disk)
        XCTAssertEqual(icon.image, .file(Self.file))
        XCTAssertEqual(icon.dragURL, Self.file)
        XCTAssertTrue(icon.isDraggable)
        XCTAssertEqual(disk.asked, [Self.file])
    }

    @MainActor func testACompletedDownloadWhoseFileIsGoneShowsItsTypeAndDoesNotDrag() {
        let disk = Disk()
        let icon = resolve(.completed, disk: disk)
        XCTAssertEqual(icon.image, .type(.pdf))
        XCTAssertNil(icon.dragURL)
        XCTAssertFalse(icon.isDraggable)
    }

    /// A download in flight has its partial file at its destination already;
    /// a failed or cancelled one may have left it there. None drags, and the
    /// disk is not even asked.
    @MainActor func testOnlyACompletedDownloadDragsWhateverIsOnDisk() {
        for state: DownloadItem.State in [.downloading, .failed("Network"), .failed("Interrupted"), .cancelled] {
            let disk = Disk([Self.file])
            let icon = resolve(state, disk: disk)
            XCTAssertEqual(icon.image, .type(.pdf), "\(state)")
            XCTAssertNil(icon.dragURL, "\(state)")
            XCTAssertEqual(disk.asked, [], "\(state): the state is checked before the disk")
        }
    }

    @MainActor func testADownloadWithoutADestinationShowsItsTypeAndDoesNotDrag() {
        let disk = Disk([Self.file])
        let icon = resolve(.completed, destination: nil, disk: disk)
        XCTAssertEqual(icon.image, .type(.pdf))
        XCTAssertNil(icon.dragURL)
        XCTAssertEqual(disk.asked, [])
    }

    /// A row saved before WebKit chose a destination stores an empty path. It
    /// loads with no destination (not the working directory), so it neither
    /// drags nor asks the disk about a directory.
    @MainActor func testARowSavedWithAnEmptyPathDoesNotDrag() {
        let record = DownloadRecord(id: UUID().uuidString, filename: "report.pdf", sourceURL: nil,
                                    destinationURL: "", totalBytes: 10, bytesWritten: 10, state: "completed",
                                    createdAt: Date(), completedAt: Date())
        let item = DownloadItem(record: record)
        XCTAssertNil(item.destinationURL)
        let disk = Disk([URL(fileURLWithPath: FileManager.default.currentDirectoryPath)])
        let icon = DownloadProxyIcon.resolve(state: item.state, filename: item.filename,
                                             destinationURL: item.destinationURL, fileExists: disk.exists)
        XCTAssertEqual(icon.image, .type(.pdf))
        XCTAssertNil(icon.dragURL)
        XCTAssertEqual(disk.asked, [])
    }

    /// A non-file URL is no destination either.
    @MainActor func testADestinationThatIsNotAFileURLDoesNotDrag() throws {
        let web = try XCTUnwrap(URL(string: "https://example.com/report.pdf"))
        let disk = Disk([web])
        XCTAssertNil(resolve(.completed, destination: web, disk: disk).dragURL)
        XCTAssertEqual(disk.asked, [])
    }

    @MainActor func testTheTypeComesFromTheNameOrElseTheDestination() {
        let disk = Disk()
        let zip = URL(fileURLWithPath: "/tmp/Downloads/archive.zip")
        XCTAssertEqual(resolve(.downloading, filename: "", destination: zip, disk: disk).image, .type(.zip),
                       "no name yet: the destination's")
        XCTAssertEqual(resolve(.downloading, filename: "", destination: nil, disk: disk).image, .genericDocument,
                       "no name and no destination (a download WebKit has not named yet)")
        XCTAssertEqual(resolve(.failed("x"), filename: "photo.PNG", destination: zip, disk: disk).image,
                       .type(.png), "the name wins, whatever its case")
    }

    @MainActor func testAnUnknownTypeShowsTheGenericDocument() {
        XCTAssertEqual(DownloadProxyIcon.typeImage(forFileNamed: "data.zzqq-unknown-ext"), .genericDocument,
                       "an extension nobody declares (UTType answers with a dynamic type)")
        XCTAssertEqual(DownloadProxyIcon.typeImage(forFileNamed: "README"), .genericDocument, "no extension")
        XCTAssertEqual(DownloadProxyIcon.typeImage(forFileNamed: ""), .genericDocument)
        XCTAssertEqual(DownloadProxyIcon.typeImage(forFileNamed: ".hidden"), .genericDocument)
        XCTAssertEqual(DownloadProxyIcon.typeImage(forFileNamed: "a.tar.gz"), .type(.gzip))
        XCTAssertEqual(DownloadProxyIcon.typeImage(forFileNamed: "Setup.dmg"),
                       .type(UTType(filenameExtension: "dmg")!))
    }

    // MARK: - The drag

    @MainActor func testTheDragOffersOnlyACopyInAndOutsideDetour() {
        XCTAssertEqual(DownloadProxyIcon.operationMask(for: .outsideApplication), .copy,
                       "a Finder drop copies; the original stays in Downloads")
        XCTAssertEqual(DownloadProxyIcon.operationMask(for: .withinApplication), .copy,
                       "a page's file input in Detour takes it too")
    }

    @MainActor func testAPressBecomesADragOnlyPastTheThreshold() {
        let start = NSPoint(x: 10, y: 10)
        XCTAssertFalse(DownloadProxyIcon.isDrag(from: start, to: start))
        XCTAssertFalse(DownloadProxyIcon.isDrag(from: start, to: NSPoint(x: 12, y: 11)))
        XCTAssertTrue(DownloadProxyIcon.isDrag(from: start, to: NSPoint(x: 13, y: 10)))
        XCTAssertTrue(DownloadProxyIcon.isDrag(from: start, to: NSPoint(x: 10, y: 4)))
    }

    // MARK: - Which click opens the file

    @MainActor func testOnlyASingleClickOnACompletedDownloadOpensIt() {
        XCTAssertEqual(DownloadRowClick.fileToOpen(state: .completed, destinationURL: Self.file, clickCount: 1),
                       Self.file)
        XCTAssertNil(DownloadRowClick.fileToOpen(state: .completed, destinationURL: Self.file, clickCount: 2),
                     "a double-click's second release opens nothing more")
        XCTAssertNil(DownloadRowClick.fileToOpen(state: .completed, destinationURL: nil, clickCount: 1))
        for state: DownloadItem.State in [.downloading, .failed("x"), .cancelled] {
            XCTAssertNil(DownloadRowClick.fileToOpen(state: state, destinationURL: Self.file, clickCount: 1),
                         "\(state)")
        }
    }

    // MARK: - The popover's cache

    @MainActor private final class Spy {
        let disk: Disk
        var opened: [URL] = []
        var revealed: [URL] = []
        var images: [DownloadProxyIcon.Image] = []
        init(_ disk: Disk) { self.disk = disk }
        var actions: DownloadFileActions {
            DownloadFileActions(open: { self.opened.append($0) }, reveal: { self.revealed.append($0) },
                                fileExists: { self.disk.exists($0) },
                                image: { image in
                                    self.images.append(image)
                                    return NSImage(size: NSSize(width: 32, height: 32))
                                })
        }
    }

    /// A row is configured again on every reload; the disk is read once per
    /// change of state, name or destination, and again only when forgotten.
    @MainActor func testTheCacheReadsTheDiskOncePerChangeOfState() {
        let spy = Spy(Disk([Self.file]))
        let cache = DownloadProxyIconCache(actions: spy.actions)
        let item = DownloadItem(filename: "report.pdf", sourceURL: nil)
        item.destinationURL = Self.file

        XCTAssertFalse(cache.icon(for: item).icon.isDraggable)
        item.bytesWritten = 5
        item.fractionCompleted = 0.5
        XCTAssertFalse(cache.icon(for: item).icon.isDraggable)
        XCTAssertEqual(spy.disk.asked, [], "in flight: never the disk")
        XCTAssertEqual(spy.images, [.type(.pdf)], "and one image lookup across progress")

        item.markCompleted(at: Date())
        XCTAssertTrue(cache.icon(for: item).icon.isDraggable)
        XCTAssertTrue(cache.icon(for: item).icon.isDraggable)
        XCTAssertEqual(spy.disk.asked, [Self.file], "completed: once")
        XCTAssertEqual(spy.images, [.type(.pdf), .file(Self.file)])

        spy.disk.existing = []
        XCTAssertTrue(cache.icon(for: item).icon.isDraggable, "kept until something changes")
        cache.forget(item)
        XCTAssertFalse(cache.icon(for: item).icon.isDraggable, "forgotten: the disk is read again")
        XCTAssertEqual(spy.disk.asked, [Self.file, Self.file])
    }

    // MARK: - The icon view's press

    private final class PressSpy: NSView {
        var downs = 0
        var ups = 0
        override func mouseDown(with event: NSEvent) { downs += 1 }
        override func mouseUp(with event: NSEvent) { ups += 1 }
    }

    @MainActor private func event(_ type: NSEvent.EventType, at point: NSPoint, clickCount: Int = 1) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: 0, windowNumber: 0,
                           context: nil, eventNumber: 0, clickCount: clickCount,
                           pressure: type == .leftMouseUp ? 0 : 1)!
    }

    @MainActor private struct IconFixture {
        let parent: PressSpy
        let icon: DownloadProxyIconView
        var clicks: [Int] { clicksBox.values }
        var drags: [URL] { dragsBox.values }
        var missing: Int { missingBox.values.count }
        let clicksBox = Box<Int>()
        let dragsBox = Box<URL>()
        let missingBox = Box<Void>()
    }

    @MainActor private final class Box<T> { var values: [T] = [] }

    @MainActor private func makeIcon(dragURL: URL?, disk: Disk = Disk([DownloadProxyIconTests.file])) -> IconFixture {
        let parent = PressSpy(frame: NSRect(x: 0, y: 0, width: 100, height: 60))
        let icon = DownloadProxyIconView(frame: NSRect(x: 8, y: 14, width: 32, height: 32))
        parent.addSubview(icon)
        let fixture = IconFixture(parent: parent, icon: icon)
        icon.configure(image: NSImage(size: NSSize(width: 32, height: 32)), dragURL: dragURL, filename: "report.pdf")
        icon.fileExists = disk.exists
        icon.onClick = { fixture.clicksBox.values.append($0) }
        icon.beginDrag = { url, _ in fixture.dragsBox.values.append(url) }
        icon.onFileMissing = { fixture.missingBox.values.append(()) }
        return fixture
    }

    @MainActor func testAPressReleasedInPlaceIsAClick() {
        let f = makeIcon(dragURL: Self.file)
        f.icon.mouseDown(with: event(.leftMouseDown, at: NSPoint(x: 20, y: 20)))
        f.icon.mouseUp(with: event(.leftMouseUp, at: NSPoint(x: 20, y: 20)))
        XCTAssertEqual(f.clicks, [1])
        XCTAssertEqual(f.drags, [])
        XCTAssertEqual(f.parent.downs, 0, "the icon keeps a press it can drag")
    }

    @MainActor func testAPressThatWobblesBelowTheThresholdIsStillAClick() {
        let f = makeIcon(dragURL: Self.file)
        f.icon.mouseDown(with: event(.leftMouseDown, at: NSPoint(x: 20, y: 20)))
        f.icon.mouseDragged(with: event(.leftMouseDragged, at: NSPoint(x: 21, y: 21)))
        f.icon.mouseUp(with: event(.leftMouseUp, at: NSPoint(x: 21, y: 21)))
        XCTAssertEqual(f.clicks, [1])
        XCTAssertEqual(f.drags, [])
    }

    /// A press that becomes a drag never clicks (never opens the file), on
    /// release or after the session ends.
    @MainActor func testAPressThatDragsStartsOneDragAndNeverClicks() {
        let f = makeIcon(dragURL: Self.file)
        f.icon.mouseDown(with: event(.leftMouseDown, at: NSPoint(x: 20, y: 20)))
        f.icon.mouseDragged(with: event(.leftMouseDragged, at: NSPoint(x: 30, y: 20)))
        f.icon.mouseDragged(with: event(.leftMouseDragged, at: NSPoint(x: 60, y: 20)))
        XCTAssertEqual(f.drags, [Self.file], "one session, for the file")
        f.icon.mouseUp(with: event(.leftMouseUp, at: NSPoint(x: 60, y: 20)))
        XCTAssertEqual(f.clicks, [])
        XCTAssertEqual(f.parent.ups, 0, "the release is not passed on to the row either")

        // The next press is a fresh one.
        f.icon.mouseDown(with: event(.leftMouseDown, at: NSPoint(x: 20, y: 20)))
        f.icon.mouseUp(with: event(.leftMouseUp, at: NSPoint(x: 20, y: 20)))
        XCTAssertEqual(f.clicks, [1])
    }

    @MainActor func testADragWhoseFileIsGoneStartsNothingAndDoesNotClick() {
        let f = makeIcon(dragURL: Self.file, disk: Disk())
        f.icon.mouseDown(with: event(.leftMouseDown, at: NSPoint(x: 20, y: 20)))
        f.icon.mouseDragged(with: event(.leftMouseDragged, at: NSPoint(x: 40, y: 20)))
        f.icon.mouseUp(with: event(.leftMouseUp, at: NSPoint(x: 40, y: 20)))
        XCTAssertEqual(f.drags, [])
        XCTAssertEqual(f.missing, 1, "the row is told, to show the icon as not draggable")
        XCTAssertEqual(f.clicks, [])
    }

    /// The row reacts to a missing file by showing the icon as not draggable,
    /// mid-press; the press stays a drag, so its release still goes nowhere.
    @MainActor func testADragWhoseFileIsGoneKeepsItsReleaseWhenTheRowReconfiguresTheIcon() {
        let f = makeIcon(dragURL: Self.file, disk: Disk())
        f.icon.onFileMissing = { [icon = f.icon] in
            icon.configure(image: NSImage(size: NSSize(width: 32, height: 32)), dragURL: nil, filename: "report.pdf")
        }
        f.icon.mouseDown(with: event(.leftMouseDown, at: NSPoint(x: 20, y: 20)))
        f.icon.mouseDragged(with: event(.leftMouseDragged, at: NSPoint(x: 40, y: 20)))
        f.icon.mouseDragged(with: event(.leftMouseDragged, at: NSPoint(x: 50, y: 20)))
        f.icon.mouseUp(with: event(.leftMouseUp, at: NSPoint(x: 50, y: 20)))
        XCTAssertEqual(f.clicks, [])
        XCTAssertEqual(f.parent.ups, 0, "the release is not handed to the row")
        XCTAssertEqual(f.icon.alphaValue, DownloadProxyIconView.disabledAlpha)
    }

    /// A press on an icon whose file changes before the release (the cell was
    /// reused for another download) does not click.
    @MainActor func testAPressIsDroppedWhenTheIconIsReconfiguredForAnotherFile() {
        let f = makeIcon(dragURL: Self.file)
        f.icon.mouseDown(with: event(.leftMouseDown, at: NSPoint(x: 20, y: 20)))
        f.icon.configure(image: NSImage(size: NSSize(width: 32, height: 32)),
                         dragURL: URL(fileURLWithPath: "/tmp/Downloads/other.pdf"), filename: "other.pdf")
        f.icon.mouseUp(with: event(.leftMouseUp, at: NSPoint(x: 20, y: 20)))
        XCTAssertEqual(f.clicks, [])
    }

    /// An icon that does not drag is dimmed and hands its press to the row
    /// (up the responder chain, to the table, as the row's labels do).
    @MainActor func testAnIconThatDoesNotDragIsDimmedAndPassesThePressOn() {
        let f = makeIcon(dragURL: nil)
        XCTAssertEqual(f.icon.alphaValue, DownloadProxyIconView.disabledAlpha)
        XCTAssertNil(f.icon.toolTip)
        XCTAssertFalse(f.icon.acceptsFirstMouse(for: nil))
        f.icon.mouseDown(with: event(.leftMouseDown, at: NSPoint(x: 20, y: 20)))
        f.icon.mouseDragged(with: event(.leftMouseDragged, at: NSPoint(x: 60, y: 20)))
        f.icon.mouseUp(with: event(.leftMouseUp, at: NSPoint(x: 60, y: 20)))
        XCTAssertEqual(f.drags, [])
        XCTAssertEqual(f.clicks, [])
        XCTAssertEqual(f.parent.downs, 1)
        XCTAssertEqual(f.parent.ups, 1)

        f.icon.configure(image: NSImage(size: NSSize(width: 32, height: 32)), dragURL: Self.file,
                         filename: "report.pdf")
        XCTAssertEqual(f.icon.alphaValue, 1)
        XCTAssertNotNil(f.icon.toolTip)
        XCTAssertTrue(f.icon.acceptsFirstMouse(for: nil))
    }

    @MainActor func testTheIconNotItsImageTakesThePress() {
        let f = makeIcon(dragURL: Self.file)
        f.icon.layoutSubtreeIfNeeded()
        XCTAssertTrue(f.parent.hitTest(NSPoint(x: 24, y: 30)) === f.icon)
    }

    // MARK: - The popover

    @MainActor private struct PopoverFixture {
        let spy: Spy
        let manager: DownloadManager
        let controller: DownloadPopoverViewController
        let window: NSWindow
        let completed: DownloadItem
        let inFlight: DownloadItem

        var table: NSTableView { controller.tableView }

        func row(of item: DownloadItem) -> Int {
            manager.items(in: .normal).firstIndex { $0 === item } ?? -1
        }

        func cell(of item: DownloadItem) -> DownloadCellView? {
            table.view(atColumn: 0, row: row(of: item), makeIfNecessary: false) as? DownloadCellView
        }
    }

    @MainActor private func makePopover() throws -> PopoverFixture {
        let database = try AppDatabase(dbQueue: try DatabaseQueue())
        let manager = DownloadManager(database: database, scheduler: { _, _ in {} })
        let spy = Spy(Disk([Self.file]))

        let inFlight = manager.addManualItem(filename: "partial.zip", sourceURL: nil, scope: .normal)
        inFlight.destinationURL = URL(fileURLWithPath: "/tmp/Downloads/partial.zip")
        let completed = manager.addManualItem(filename: "report.pdf", sourceURL: nil, scope: .normal)
        completed.destinationURL = Self.file
        manager.downloadDidEnd(completed)

        let controller = DownloadPopoverViewController(scope: .normal, manager: manager, actions: spy.actions)
        // Borderless: it cannot become key, so the table runs its own press
        // tracking for a synthesized press (it gives up on a press in a
        // window that is not key but could become key).
        let window = NSWindow(contentRect: NSRect(x: 200, y: 200, width: 320, height: 300), styleMask: [.borderless],
                              backing: .buffered, defer: false)
        window.contentView = controller.view
        window.layoutIfNeeded()
        controller.tableView.layoutSubtreeIfNeeded()
        return PopoverFixture(spy: spy, manager: manager, controller: controller, window: window,
                              completed: completed, inFlight: inFlight)
    }

    @MainActor func testTheRowsShowTheirIconsAndOnlyTheCompletedOneDrags() throws {
        let f = try makePopover()
        let done = try XCTUnwrap(f.cell(of: f.completed))
        let partial = try XCTUnwrap(f.cell(of: f.inFlight))
        XCTAssertEqual(done.iconView.dragURL, Self.file)
        XCTAssertEqual(done.iconView.alphaValue, 1)
        XCTAssertNil(partial.iconView.dragURL)
        XCTAssertEqual(partial.iconView.alphaValue, DownloadProxyIconView.disabledAlpha)
        XCTAssertNotNil(partial.iconView.image)
        XCTAssertEqual(Set(f.spy.images), [.file(Self.file), .type(.zip)])
    }

    /// A press on a row runs `shouldSelectRow` before anyone knows whether it
    /// is a click; it must not open the file (it used to).
    @MainActor func testSelectingARowOpensNothing() throws {
        let f = try makePopover()
        XCTAssertFalse(f.controller.tableView(f.table, shouldSelectRow: f.row(of: f.completed)))
        XCTAssertEqual(f.spy.opened, [])
    }

    /// A click on a completed row (press and release in place) opens its
    /// file once; one on a row still downloading opens nothing. Driven
    /// through the table's own press tracking, which takes the release off
    /// the queue.
    @MainActor func testAClickOnACompletedRowOpensItsFileOnce() throws {
        let f = try makePopover()
        try click(f, row: f.row(of: f.completed))
        XCTAssertEqual(f.spy.opened, [Self.file])
        XCTAssertEqual(f.table.selectedRow, -1, "rows never select")

        try click(f, row: f.row(of: f.inFlight))
        XCTAssertEqual(f.spy.opened, [Self.file], "a download in flight opens nothing")
    }

    @MainActor func testAClickOnTheIconOpensTheFileAndADragDoesNot() throws {
        let f = try makePopover()
        let icon = try XCTUnwrap(f.cell(of: f.completed)).iconView
        icon.beginDrag = { _, _ in }
        icon.mouseDown(with: event(.leftMouseDown, at: .zero))
        icon.mouseUp(with: event(.leftMouseUp, at: .zero))
        XCTAssertEqual(f.spy.opened, [Self.file])

        icon.mouseDown(with: event(.leftMouseDown, at: .zero))
        icon.mouseDragged(with: event(.leftMouseDragged, at: NSPoint(x: 40, y: 0)))
        icon.mouseUp(with: event(.leftMouseUp, at: NSPoint(x: 40, y: 0)))
        XCTAssertEqual(f.spy.opened, [Self.file], "the drag opened nothing")

        icon.mouseDown(with: event(.leftMouseDown, at: .zero, clickCount: 2))
        icon.mouseUp(with: event(.leftMouseUp, at: .zero, clickCount: 2))
        XCTAssertEqual(f.spy.opened, [Self.file], "a double-click's second click opens nothing more")
    }

    /// A press at a row's icon reaches the icon, not the table: the window's
    /// own hit test (with the press current, as during dispatch) finds the
    /// icon view, for a draggable icon and a dimmed one.
    @MainActor func testAPressOnARowsIconReachesTheIcon() throws {
        let f = try makePopover()
        for item in [f.completed, f.inFlight] {
            let icon = try XCTUnwrap(f.cell(of: item)).iconView
            let centre = icon.convert(NSPoint(x: icon.bounds.midX, y: icon.bounds.midY), to: nil)
            let hit = AutomationInput.hitView(at: centre, in: f.window)
            XCTAssertTrue(hit === icon, "\(item.filename): hit \(hit.map { String(describing: type(of: $0)) } ?? "nil")")
        }
    }

    @MainActor func testRevealUsesTheInjectedAction() throws {
        let f = try makePopover()
        let cell = try XCTUnwrap(f.cell(of: f.completed))
        cell.onReveal?()
        XCTAssertEqual(f.spy.revealed, [Self.file])
        XCTAssertEqual(f.spy.opened, [])
    }

    /// A left click at the middle of `row`'s filename area (clear of the icon
    /// and the button): the press is handed to the table, whose tracking
    /// loop takes the release, posted first, off the queue.
    @MainActor private func click(_ f: PopoverFixture, row: Int) throws {
        XCTAssertGreaterThanOrEqual(row, 0)
        let rect = f.table.rect(ofRow: row)
        let point = f.table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
        let number = f.window.windowNumber
        let down = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: number, context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
        let up = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: number, context: nil, eventNumber: 2, clickCount: 1, pressure: 0))
        NSApp.postEvent(up, atStart: true)
        f.table.mouseDown(with: down)
        // Nothing of the click is left queued for the next test.
        _ = NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .eventTracking, dequeue: true)
    }
}
