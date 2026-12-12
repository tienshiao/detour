import AppKit
import WebKit

/// Prints a page (TASK-416): builds the print operation from its web view and
/// runs it as a sheet on the window showing it, for File › Print and for the
/// page's own `window.print()`.
///
/// What WebKit does here (measured on macOS 26, `docs/harness/task416`):
/// - `NSPrintOperation.run()` on a web view's operation never returns and
///   writes an ever-growing file; only `runModal(for:…)` works.
/// - `window.print()` reaches the UI delegate's private
///   `_webView:printFrame:pdfFirstPageSize:completionHandler:` as a
///   synchronous call: the page's script waits until the handler runs, and a
///   handler that is released without being called raises an exception
///   (a crash). `ScriptPrint` calls it exactly once.
/// - With AppKit's `headerAndFooter` setting on, AppKit draws the job title
///   and the date at the top of each page and "Page n of m" at the bottom;
///   the page address comes only from the UI delegate's private footer
///   methods. The stock panel has no control for the setting:
///   `PrintOptionsAccessory` adds one.
enum PagePrinter {

    /// Runs `operation` for `window` and calls back once it has ended,
    /// printed or cancelled. The default shows the print panel as a sheet;
    /// tests replace it with one that saves to a file without a panel (a
    /// panel left to the default printer would print on paper).
    typealias Presenter = (_ operation: NSPrintOperation, _ window: NSWindow,
                           _ completion: @escaping Completion) -> Void
    /// Called on the main thread once the operation has ended.
    typealias Completion = @MainActor @Sendable (_ printed: Bool) -> Void

    static var presenter: Presenter = { operation, window, completion in
        run(operation, in: window, showsPanel: true, completion: completion)
    }

    /// The clock the script-print throttle reads.
    static var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }

    /// Pages' `window.print()` calls, across windows: a page keeps its
    /// back-off when its tab moves to another window.
    static var scriptThrottle = ScriptPrintThrottle()

    /// The operation that prints `webView`'s whole page, or the frame
    /// `frame` (a `_WKFrameHandle` WebKit handed the print delegate) when one
    /// is given, through WebKit's private frame variant when it has it.
    static func operation(for webView: WKWebView, frame: AnyObject? = nil) -> NSPrintOperation {
        let info = NSPrintInfo.shared.copy() as? NSPrintInfo ?? NSPrintInfo()
        // Off in AppKit by default; the panel's own section turns it on or off.
        info.dictionary()[NSPrintInfo.AttributeKey.headerAndFooter] =
            PrintOptionsAccessory.printsHeadersAndFootersPreference
        var operation: NSPrintOperation?
        let frameSelector = NSSelectorFromString("_printOperationWithPrintInfo:forFrame:")
        if let frame, webView.responds(to: frameSelector) {
            operation = webView.perform(frameSelector, with: info, with: frame)?.takeUnretainedValue() as? NSPrintOperation
        }
        let result = operation ?? webView.printOperation(with: info)
        // The printing view starts with a zero frame; give it the page's.
        result.view?.frame = webView.bounds
        result.jobTitle = jobTitle(title: webView.title, url: webView.url)
        result.printPanel.addAccessoryController(PrintOptionsAccessory())
        return result
    }

    /// The job's name: what the panel shows, what AppKit prints at the top
    /// of each page with headers and footers on, and what Save as PDF
    /// proposes as the file name. The page's title as it is, else its host.
    /// Not cleaned up for a file name: the header would print the cleaned-up
    /// text, and Save as PDF needs none (measured 2026-12-12: "10:30 / Notes"
    /// is proposed as the Finder name "10/30 / Notes", a colon's usual display,
    /// with the real title in the PDF's Title field).
    static func jobTitle(title: String?, url: URL?) -> String {
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let fallback = url.map { $0.isFileURL ? $0.lastPathComponent : ($0.host() ?? "") } ?? ""
        let name = !trimmed.isEmpty ? trimmed : fallback
        return name.isEmpty ? "Untitled" : name
    }

    /// File › Print: the print panel for `webView`'s page, on `window`.
    static func printPage(_ webView: WKWebView, in window: NSWindow) {
        presenter(operation(for: webView), window) { _ in }
    }

    /// Whether `webView` shows a document Print can print: it has committed
    /// a page. A tab still loading its first page, or one that failed before
    /// anything loaded, has none. `url` cannot tell: it is the provisional
    /// address while the first load is under way, and a page loaded from a
    /// string has no back-forward item; WebKit's private `_committedURL` is
    /// set exactly at the first commit.
    static func hasDocument(_ webView: WKWebView?) -> Bool {
        guard let webView else { return false }
        let committedURL = NSSelectorFromString("_committedURL")
        guard webView.responds(to: committedURL) else { return webView.url != nil }
        return webView.perform(committedURL)?.takeUnretainedValue() is URL
    }

    /// Runs `operation` window-modally for `window`, with the print panel as a
    /// sheet when `showsPanel` (tests run it without one, saving to a file).
    static func run(_ operation: NSPrintOperation, in window: NSWindow, showsPanel: Bool,
                    completion: @escaping Completion) {
        operation.showsPrintPanel = showsPanel
        operation.showsProgressPanel = showsPanel
        let runner = SheetRunner(completion)
        // Retained until the operation reports back through `contextInfo`.
        operation.runModal(for: window, delegate: runner,
                           didRun: #selector(SheetRunner.printOperationDidRun(_:success:contextInfo:)),
                           contextInfo: Unmanaged.passRetained(runner).toOpaque())
    }

    /// The operation's modal delegate. AppKit calls `didRun` on the thread
    /// that ran the job, a secondary one when the panel is not shown
    /// (measured: an isolation trap on the main-actor version), so it is
    /// nonisolated and hands the result to the main thread.
    private nonisolated final class SheetRunner: NSObject, Sendable {
        private let completion: Completion
        init(_ completion: @escaping Completion) { self.completion = completion }

        @objc func printOperationDidRun(_ operation: NSPrintOperation, success: Bool,
                                        contextInfo: UnsafeMutableRawPointer?) {
            if let contextInfo { Unmanaged<SheetRunner>.fromOpaque(contextInfo).release() }
            let completion = self.completion
            Task { @MainActor in completion(success) }
        }
    }

    // MARK: - Header and footer

    /// The height WebKit reserves for the footer, inside the page margins.
    /// Constant, as WebKit sizes the margins from it before the panel's
    /// options are known. No header is reserved: AppKit's own header (job
    /// title and date) is drawn outside the margins, and a title of ours
    /// printed it a second time.
    static let footerHeight: CGFloat = 14

    /// Whether "Print headers and footers" (`PrintOptionsAccessory`) is on
    /// for the operation being drawn.
    private static var headersAndFootersOn: Bool {
        guard let info = NSPrintOperation.current?.printInfo else { return false }
        return (info.dictionary()[NSPrintInfo.AttributeKey.headerAndFooter] as? Bool) ?? false
    }

    /// The page address, at the bottom left. AppKit draws "Page n of m" at the
    /// bottom right.
    static func drawFooter(url: URL?, in rect: CGRect) {
        guard headersAndFootersOn, let url else { return }
        draw(url.absoluteString, in: rect, truncation: .byTruncatingMiddle)
    }

    private static func draw(_ text: String, in rect: CGRect, truncation: NSLineBreakMode) {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = truncation
        // Paper is white whatever the app's appearance.
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 9), .foregroundColor: NSColor.black, .paragraphStyle: style,
        ]
        NSAttributedString(string: text, attributes: attributes)
            .draw(with: rect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }
}

/// One page's `window.print()` (TASK-416): the panel when the window's rules
/// allow it, else nothing. WebKit's completion handler is called exactly once
/// on every path, also when the panel never reports back.
enum ScriptPrint {

    /// Answers WebKit's print request for `webView`'s page. `decision` is
    /// the window's `PagePrintRules.scriptPrintDecision`; `page` keys the
    /// throttle; `tab` is told the page is waiting on a dialog, so a frozen
    /// page is not taken for a hung one (TASK-176).
    static func handle(_ decision: PagePrintRules.ScriptPrintDecision, webView: WKWebView, frame: AnyObject?,
                       page: ScriptPrintThrottle.PageKey, tab: BrowserTab?, window: NSWindow?,
                       completionHandler: @escaping () -> Void) {
        guard decision == .showPanel, let window else {
            completionHandler()
            return
        }
        PagePrinter.scriptThrottle.panelDidOpen(for: page)
        tab?.scriptDialogDidBegin()
        var closeObserver: (any NSObjectProtocol)?
        let finish = OnceCallback {
            if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
            PagePrinter.scriptThrottle.panelDidClose(for: page, now: PagePrinter.now())
            tab?.scriptDialogDidEnd()
            completionHandler()
        }
        // A window closed under its sheet need not report the operation's
        // end; the page must not stay frozen in print() for it. Weakly: the
        // presenter's completion is what keeps `finish` alive, so a presenter
        // that drops it still releases the page through `finish`'s deinit.
        closeObserver = NotificationCenter.default.addMainObserver(
            forName: NSWindow.willCloseNotification, object: window) { [weak finish] _ in finish?.call() }
        PagePrinter.presenter(PagePrinter.operation(for: webView, frame: frame), window) { _ in finish.call() }
    }
}

/// Calls its body once: on the first `call()`, or when released without one.
final class OnceCallback {
    private var body: (() -> Void)?

    init(_ body: @escaping () -> Void) { self.body = body }

    func call() {
        let body = self.body
        self.body = nil
        body?()
    }

    /// Isolated: the body touches main-actor state; the last reference goes
    /// on the main thread in practice (AppKit's print callbacks), and the
    /// call hops there otherwise.
    isolated deinit {
        call()
    }
}
