import AppKit
import WebKit
import XCTest
@testable import Detour

/// TASK-416: the print panel's "Print headers and footers" section. AppKit
/// leaves the setting off and its stock panel has no control for it, so the
/// title and address never reached paper until Detour added one.
nonisolated final class PrintOptionsAccessoryTests: XCTestCase {

    private var savedDefaults: UserDefaults?
    private var suite = ""

    @MainActor override func setUp() async throws {
        try await super.setUp()
        savedDefaults = PrintOptionsAccessory.defaults
        suite = "PrintOptionsAccessoryTests-\(UUID().uuidString)"
        PrintOptionsAccessory.defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    @MainActor override func tearDown() async throws {
        if let savedDefaults { PrintOptionsAccessory.defaults = savedDefaults }
        UserDefaults().removePersistentDomain(forName: suite)
        try await super.tearDown()
    }

    private static func headerAndFooter(_ info: NSPrintInfo) -> Bool? {
        info.dictionary()[NSPrintInfo.AttributeKey.headerAndFooter] as? Bool
    }

    @MainActor func testHeadersAndFootersStartOnAndTheChoiceIsRemembered() {
        XCTAssertTrue(PrintOptionsAccessory.printsHeadersAndFootersPreference, "on until turned off, as in Safari")
        PrintOptionsAccessory.printsHeadersAndFootersPreference = false
        XCTAssertFalse(PrintOptionsAccessory.printsHeadersAndFootersPreference)
        XCTAssertEqual(PrintOptionsAccessory.defaults.object(forKey: PrintOptionsAccessory.headersAndFootersDefaultsKey) as? Bool,
                       false, "kept in the injected defaults, not the production domain")
    }

    @MainActor func testTheCheckboxReadsAndWritesThePanelsPrintInfo() throws {
        let accessory = PrintOptionsAccessory()
        let info = NSPrintInfo()
        info.dictionary()[NSPrintInfo.AttributeKey.headerAndFooter] = true
        accessory.representedObject = info
        let checkbox = try XCTUnwrap(accessory.view.subviews.compactMap { $0 as? NSButton }.first)
        XCTAssertEqual(checkbox.title, "Print headers and footers")
        XCTAssertEqual(checkbox.state, .on, "shows the print info's setting")
        // The panel sizes the section from the view's frame: it must hold the
        // checkbox with its padding before any layout pass.
        XCTAssertGreaterThanOrEqual(accessory.view.frame.height, checkbox.fittingSize.height + 24,
                                    "a frame too short leaves the checkbox outside the section's group")
        XCTAssertGreaterThanOrEqual(accessory.view.frame.width, checkbox.fittingSize.width + 20)

        checkbox.performClick(nil)
        XCTAssertEqual(checkbox.state, .off)
        XCTAssertEqual(Self.headerAndFooter(info), false, "the click writes the operation's print info")
        XCTAssertFalse(accessory.printsHeadersAndFooters)
        XCTAssertFalse(PrintOptionsAccessory.printsHeadersAndFootersPreference, "and is remembered")

        let other = NSPrintInfo()
        other.dictionary()[NSPrintInfo.AttributeKey.headerAndFooter] = true
        accessory.representedObject = other
        XCTAssertEqual(checkbox.state, .on, "a new print info resyncs the checkbox")
    }

    /// The panel redraws its preview and its summary when these change: both
    /// must notify KVO observers when the checkbox is clicked.
    @MainActor func testThePreviewAndSummaryFollowTheCheckbox() throws {
        let accessory = PrintOptionsAccessory()
        accessory.representedObject = NSPrintInfo()
        XCTAssertEqual(accessory.keyPathsForValuesAffectingPreview(), ["printsHeadersAndFooters"])
        XCTAssertEqual(accessory.localizedSummaryItems().first?[.itemName], "Headers and Footers")
        XCTAssertEqual(accessory.localizedSummaryItems().first?[.itemDescription], "Off")

        let observer = KVOCounter()
        accessory.addObserver(observer, forKeyPath: "printsHeadersAndFooters", options: [], context: nil)
        accessory.addObserver(observer, forKeyPath: "localizedSummaryItems", options: [], context: nil)
        defer {
            accessory.removeObserver(observer, forKeyPath: "printsHeadersAndFooters")
            accessory.removeObserver(observer, forKeyPath: "localizedSummaryItems")
        }
        let checkbox = try XCTUnwrap(accessory.view.subviews.compactMap { $0 as? NSButton }.first)
        checkbox.performClick(nil)

        XCTAssertTrue(observer.keyPaths.contains("printsHeadersAndFooters"), "the preview is redrawn")
        XCTAssertTrue(observer.keyPaths.contains("localizedSummaryItems"), "the summary is updated")
        XCTAssertEqual(accessory.localizedSummaryItems().first?[.itemDescription], "On")
    }

    /// Every operation Print makes starts from the remembered choice and
    /// carries the section in its panel.
    @MainActor func testTheOperationCarriesTheChoiceAndTheSection() async throws {
        let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        try await loadHTMLStringAndWait(webView, html: "<title>T</title><p>page</p>",
                                        baseURL: URL(string: "https://print.example/"))
        let sharedBefore = Self.headerAndFooter(NSPrintInfo.shared)

        let on = PagePrinter.operation(for: webView)
        XCTAssertEqual(Self.headerAndFooter(on.printInfo), true)
        XCTAssertEqual(on.printPanel.accessoryControllers.filter { $0 is PrintOptionsAccessory }.count, 1)

        PrintOptionsAccessory.printsHeadersAndFootersPreference = false
        let off = PagePrinter.operation(for: webView)
        XCTAssertEqual(Self.headerAndFooter(off.printInfo), false)
        XCTAssertEqual(Self.headerAndFooter(NSPrintInfo.shared), sharedBefore,
                       "the shared print info is copied, not changed")
    }
}

/// Records the key paths it was told changed. KVO calls `observeValue`
/// nonisolated; these tests change the observed values on the main thread, and
/// KVO notifies synchronously on the thread that made the change.
private nonisolated final class KVOCounter: NSObject {
    // Written and read only on the main thread (see above).
    nonisolated(unsafe) var keyPaths: [String] = []
    override func observeValue(forKeyPath keyPath: String?, of object: Any?,
                               change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        if let keyPath { keyPaths.append(keyPath) }
    }
}
