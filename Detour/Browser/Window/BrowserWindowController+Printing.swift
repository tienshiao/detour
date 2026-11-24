import AppKit
import WebKit

/// Printing in a browser window (TASK-416): File › Print and a page's own
/// `window.print()`. The rules are `PagePrintRules`; the operation and the
/// sheet are `PagePrinter`'s.
extension BrowserWindowController {

    /// File › Print… (⌘P): the print panel for the Peek in front, else the
    /// selected tab (in a split, the focused pane). A window showing the tab
    /// as a snapshot takes the web view first, as Reload does, so the live
    /// page is printed, never the snapshot.
    @objc func printPage(_ sender: Any?) {
        guard canPrintPage else { return }
        ensureOwnsWebView()
        guard let window, let webView = printTargetTab?.webView else { return }
        PagePrinter.printPage(webView, in: window)
    }

    /// Print's rule (`CommandContext`).
    var canPrintPage: Bool {
        PagePrintRules.canPrint(printTarget, windowHasSheet: window?.attachedSheet != nil)
    }

    /// The tab Print prints.
    private var printTargetTab: BrowserTab? {
        isPeekShowing ? selectedTab?.peekTab : selectedTab
    }

    private var printTarget: PagePrintRules.Page? {
        let peek = isPeekShowing ? selectedTab?.peekTab.map(Self.printablePage(of:)) : nil
        return PagePrintRules.menuTarget(selected: selectedTab.map(Self.printablePage(of:)), presentedPeek: peek)
    }

    private static func printablePage(of tab: BrowserTab) -> PagePrintRules.Page {
        PagePrintRules.Page(id: tab.id, hasDocument: PagePrinter.hasDocument(tab.webView))
    }

    /// The pages this window shows live right now: the Peek in front while
    /// one is up (it covers the page behind), else every pane of the selected
    /// tab's split it hosts. A pane another window hosts (this one shows its
    /// snapshot) is not among them.
    private var livePrintablePages: [(tab: BrowserTab, webView: WKWebView)] {
        guard let window, let selected = selectedTab else { return [] }
        let tabs = isPeekShowing ? [selected.peekTab].compactMap { $0 } : splitMembers(of: selected)
        return tabs.compactMap { tab in
            guard let webView = tab.webView, webView.window === window else { return nil }
            return (tab, webView)
        }
    }

    // MARK: - window.print()

    /// A page's `window.print()` (or an iframe's): the print panel as a sheet
    /// when the page is one this window shows live, else nothing — the call
    /// returns at once, and no tab is selected or window brought forward
    /// (`PagePrintRules.scriptPrintDecision`).
    @objc(_webView:printFrame:pdfFirstPageSize:completionHandler:)
    func webView(_ webView: WKWebView, printFrame frame: AnyObject, pdfFirstPageSize size: CGSize,
                 completionHandler: @escaping () -> Void) {
        let caller = livePrintablePages.first { $0.webView === webView }?.tab
        let pageID = caller?.id
        let decision = PagePrintRules.scriptPrintDecision(
            callerID: pageID, livePageIDs: livePrintablePages.map(\.tab.id),
            windowIsVisible: isVisibleForScriptPrint,
            windowHasSheet: window?.attachedSheet != nil,
            throttleAllows: pageID.map {
                PagePrinter.scriptThrottle.allows(.init(tabID: $0, url: webView.url), now: PagePrinter.now())
            } ?? false)
        ScriptPrint.handle(decision, webView: webView, frame: frame,
                           page: .init(tabID: pageID ?? UUID(), url: webView.url), tab: caller,
                           window: window, completionHandler: completionHandler)
    }

    private var isVisibleForScriptPrint: Bool {
        guard let window else { return false }
        return window.isVisible && !window.isMiniaturized && !NSApp.isHidden
    }

    // MARK: - Header and footer

    @objc(_webViewHeaderHeight:)
    func printHeaderHeight(for webView: WKWebView) -> CGFloat { PagePrinter.headerFooterHeight }

    @objc(_webViewFooterHeight:)
    func printFooterHeight(for webView: WKWebView) -> CGFloat { PagePrinter.headerFooterHeight }

    @objc(_webView:drawHeaderInRect:forPageWithTitle:URL:)
    func webView(_ webView: WKWebView, drawPrintHeaderIn rect: CGRect, forPageWithTitle title: String, url: URL?) {
        PagePrinter.drawHeader(title: title, in: rect)
    }

    @objc(_webView:drawFooterInRect:forPageWithTitle:URL:)
    func webView(_ webView: WKWebView, drawPrintFooterIn rect: CGRect, forPageWithTitle title: String, url: URL?) {
        PagePrinter.drawFooter(url: url, in: rect)
    }
}
