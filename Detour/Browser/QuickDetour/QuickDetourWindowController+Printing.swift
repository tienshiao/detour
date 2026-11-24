import AppKit
import WebKit

/// Printing in a Quick Detour or quarantine window (TASK-416): its one page,
/// by File › Print or the page's own `window.print()`, with the browser
/// window's rules (`PagePrintRules`).
extension QuickDetourWindowController {

    @objc func printPage(_ sender: Any?) {
        guard canPrintPage, let window, let webView = tab?.webView else { return }
        PagePrinter.printPage(webView, in: window)
    }

    var canPrintPage: Bool {
        let page = tab.map { PagePrintRules.Page(id: $0.id, hasDocument: PagePrinter.hasDocument($0.webView)) }
        return PagePrintRules.canPrint(page, windowHasSheet: window?.attachedSheet != nil)
    }

    @objc(_webView:printFrame:pdfFirstPageSize:completionHandler:)
    func webView(_ webView: WKWebView, printFrame frame: AnyObject, pdfFirstPageSize size: CGSize,
                 completionHandler: @escaping () -> Void) {
        let page = tab.flatMap { $0.webView === webView && webView.window === window ? $0 : nil }
        let visible = (window?.isVisible ?? false) && !(window?.isMiniaturized ?? true) && !NSApp.isHidden
        let decision = PagePrintRules.scriptPrintDecision(
            callerID: page?.id, livePageIDs: page.map { [$0.id] } ?? [],
            windowIsVisible: visible, windowHasSheet: window?.attachedSheet != nil,
            throttleAllows: page.map {
                PagePrinter.scriptThrottle.allows(.init(tabID: $0.id, url: webView.url), now: PagePrinter.now())
            } ?? false)
        ScriptPrint.handle(decision, webView: webView, frame: frame,
                           page: .init(tabID: page?.id ?? UUID(), url: webView.url), tab: page,
                           window: window, completionHandler: completionHandler)
    }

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
