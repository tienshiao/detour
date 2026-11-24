// TASK-416 spike: how WKWebView printing behaves on this macOS (standalone, run with the sandbox off).
// WARNING: a SHOWN print panel ignores the save-to-PDF disposition and spools
// to the default printer when its Print button is pressed (it did, once, on
// 2026-11-24). The `transfer` mode therefore presses Cancel; never change it to Print.
// Build: swiftc print-spike.swift -module-cache-path $TMPDIR/mc -o print-spike
// usage: print-spike <mode> <outdir>
//   pdf        long HTML page -> PDF through printOperation(with:), panel-less, both run() and runModal(for:)
//   pdftab     load the PDF made by `pdf` into the web view and print it again
//   script     window.print() from the page: which delegate selector, does the script block, frame handles
//   nocomplete window.print() whose completion handler is never called (what WebKit does)
import AppKit
import PDFKit
import WebKit

let args = CommandLine.arguments
let mode = args.count > 1 ? args[1] : "pdf"
let outDir = URL(fileURLWithPath: args.count > 2 ? args[2] : NSTemporaryDirectory())

func log(_ s: String) { print("[spike \(String(format: "%.2f", Date().timeIntervalSince1970.truncatingRemainder(dividingBy: 1000)))] \(s)"); fflush(stdout) }

func describePDF(_ url: URL) {
    guard let doc = PDFDocument(url: url) else { log("PDF unreadable at \(url.path)"); return }
    log("PDF \(url.lastPathComponent): pages=\(doc.pageCount)")
    for i in [0, doc.pageCount - 1] where i >= 0 {
        let text = (doc.page(at: i)?.string ?? "").replacingOccurrences(of: "\n", with: " | ")
        log("  page \(i + 1) text[0..240]: \(text.prefix(240))")
        log("  page \(i + 1) bounds: \(doc.page(at: i)?.bounds(for: .mediaBox) ?? .zero)")
    }
}

final class Delegate: NSObject, WKNavigationDelegate, WKUIDelegate {
    var onFinish: (() -> Void)?
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { log("didFinish \(webView.url?.absoluteString ?? "-")"); onFinish?() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { log("didFail \(error)") }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { log("didFailProvisional \(error)") }

    var completeAfter: TimeInterval? = 2
    @objc(_webViewFooterHeight:) func footerHeight(_ w: WKWebView) -> CGFloat { log("footerHeight asked; op=\(NSPrintOperation.current != nil)"); return 14 }
    @objc(_webView:drawFooterInRect:forPageWithTitle:URL:)
    func drawFooter(_ w: WKWebView, rect: CGRect, title: String, url: URL?) {
        let hf = (NSPrintOperation.current?.printInfo.dictionary()[NSPrintInfo.AttributeKey.headerAndFooter] as? Bool) ?? false
        if !footerLogged { log("drawFooter rect=\(rect) title=\(title) url=\(url?.absoluteString ?? "nil") headerAndFooter=\(hf)"); footerLogged = true }
        guard hf else { return }
        (url?.absoluteString ?? "").draw(in: rect, withAttributes: [.font: NSFont.systemFont(ofSize: 8)])
    }
    var footerLogged = false
    @objc(_webViewHeaderHeight:) func headerHeight(_ w: WKWebView) -> CGFloat { 14 }
    @objc(_webView:drawHeaderInRect:forPageWithTitle:URL:)
    func drawHeader(_ w: WKWebView, rect: CGRect, title: String, url: URL?) {
        let hf = (NSPrintOperation.current?.printInfo.dictionary()[NSPrintInfo.AttributeKey.headerAndFooter] as? Bool) ?? false
        guard hf else { return }
        ("HDR:" + title).draw(in: rect, withAttributes: [.font: NSFont.systemFont(ofSize: 8)])
    }
    @objc(_webView:printFrame:)
    func webViewPrintFrameOld(_ webView: WKWebView, printFrame frame: AnyObject) {
        log("CALLED _webView:printFrame: frame=\(frame)")
    }
    @objc(_webView:printFrame:pdfFirstPageSize:completionHandler:)
    func webViewPrintFrame(_ webView: WKWebView, printFrame frame: AnyObject, pdfFirstPageSize size: CGSize, completionHandler: @escaping () -> Void) {
        let frameID = (frame.value(forKey: "frameID") as? NSNumber)?.stringValue ?? "?"
        log("CALLED _webView:printFrame:pdfFirstPageSize:completionHandler: frame=\(frame) frameID=\(frameID) size=\(size) isMainThread=\(Thread.isMainThread)")
        webView.evaluateJavaScript("document.title") { r, e in log("  title during print callback: \(String(describing: r)) err=\(String(describing: e))") }
        if let delay = completeAfter {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { log("  calling completionHandler"); completionHandler() }
        } else {
            log("  NOT calling completionHandler (dropping it)")
        }
    }
}

func longHTML(title: String) -> String {
    var body = "<h1 id=top>\(title) FIRSTLINE</h1>"
    for i in 1...220 { body += "<p>Paragraph \(i): lorem ipsum dolor sit amet, consectetur adipiscing elit, sed do eiusmod tempor.</p>" }
    body += "<p id=last>LASTLINE</p>"
    return "<!doctype html><html><head><title>\(title)</title></head><body>\(body)</body></html>"
}

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let window = NSWindow(contentRect: NSRect(x: -3000, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 900, height: 700), configuration: WKWebViewConfiguration())
window.contentView = webView
window.orderFrontRegardless()
let delegate = Delegate()
webView.navigationDelegate = delegate
webView.uiDelegate = delegate

var showPanel = false
func printToPDF(named name: String, useRunModal: Bool, headerFooter: Bool, then: @escaping () -> Void) {
    let url = outDir.appendingPathComponent(name)
    try? FileManager.default.removeItem(at: url)
    let info = NSPrintInfo.shared.copy() as! NSPrintInfo
    info.jobDisposition = .save
    info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = url
    info.dictionary()[NSPrintInfo.AttributeKey.headerAndFooter] = headerFooter
    let op = webView.printOperation(with: info)
    op.showsPrintPanel = showPanel
    op.showsProgressPanel = false
    log("op.view=\(String(describing: op.view)) frame=\(op.view?.frame ?? .zero) jobTitle=\(op.jobTitle ?? "nil")")
    op.view?.frame = webView.bounds
    if op.jobTitle?.isEmpty ?? true { op.jobTitle = webView.title }
    if useRunModal {
        final class Box: NSObject { var done: () -> Void = {}; @objc func didRun(_ op: NSPrintOperation, success: Bool, contextInfo: UnsafeMutableRawPointer?) { log("runModal didRun success=\(success)"); done() } }
        let box = Box()
        box.done = { describePDF(url); then(); _ = box }
        op.runModal(for: window, delegate: box, didRun: #selector(Box.didRun(_:success:contextInfo:)), contextInfo: nil)
        log("runModal returned (async)")
    } else {
        let ok = op.run()
        log("run() returned \(ok)")
        describePDF(url)
        then()
    }
}

switch mode {
case "pdf":
    delegate.onFinish = {
        delegate.onFinish = nil
        printToPDF(named: "runmodal.pdf", useRunModal: true, headerFooter: true) {
            printToPDF(named: "noheader.pdf", useRunModal: true, headerFooter: false) { exit(0) }
        }
    }
    webView.loadHTMLString(longHTML(title: "SpikeTitle"), baseURL: URL(string: "https://spike.example/page/path"))
case "pdftab":
    delegate.onFinish = {
        delegate.onFinish = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            printToPDF(named: "pdftab-runmodal.pdf", useRunModal: true, headerFooter: true) { exit(0) }
        }
    }
    let src = outDir.appendingPathComponent("runmodal.pdf")
    webView.loadFileURL(src, allowingReadAccessTo: outDir)
case "script", "nocomplete":
    if mode == "nocomplete" { delegate.completeAfter = nil }
    delegate.onFinish = {
        delegate.onFinish = nil
        let js = """
        (() => { const t = performance.now(); window.print(); document.title = 'after-print ' + Math.round(performance.now() - t) + 'ms'; return 'returned'; })()
        """
        webView.evaluateJavaScript(js) { r, e in log("main print() evaluate result=\(String(describing: r)) err=\(String(describing: e))") }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            webView.evaluateJavaScript("document.title") { r, _ in log("title after: \(String(describing: r))") }
            // iframe print
            webView.evaluateJavaScript("document.getElementById('f').contentWindow.print(); 'iframe-called'") { r, e in log("iframe print() result=\(String(describing: r)) err=\(String(describing: e))") }
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                // two calls back to back
                webView.evaluateJavaScript("window.print(); window.print(); 'double'") { r, e in log("double print() result=\(String(describing: r)) err=\(String(describing: e))") }
                DispatchQueue.main.asyncAfter(deadline: .now() + 7) { log("done"); exit(0) }
            }
        }
    }
    webView.loadHTMLString("<!doctype html><title>ScriptPage</title><body><p>main</p><iframe id=f srcdoc='<p>child frame</p>'></iframe></body>", baseURL: URL(string: "https://spike.example/"))
case "transfer":
    showPanel = true
    let windowB = NSWindow(contentRect: NSRect(x: -3000, y: 800, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
    windowB.orderFrontRegardless()
    delegate.onFinish = {
        delegate.onFinish = nil
        printToPDF(named: "transfer.pdf", useRunModal: true, headerFooter: true) { exit(0) }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            log("sheet on A: \(String(describing: window.attachedSheet))")
            window.contentView = NSView()
            windowB.contentView = webView
            log("moved web view to B; webView.window=\(webView.window == windowB ? "B" : "?")")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                guard let sheet = window.attachedSheet else { log("no sheet"); exit(4) }
                func buttons(_ v: NSView) -> [NSButton] { (v as? NSButton).map { [$0] } ?? [] + v.subviews.flatMap(buttons) }
                let all = buttons(sheet.contentView!)
                log("sheet buttons: \(all.map { $0.title })")
                // Never "Print": the shown panel spools to the default printer.
                if let cancel = all.first(where: { $0.title == "Cancel" }) { log("pressing Cancel"); cancel.performClick(nil) }
                else { window.endSheet(sheet, returnCode: .cancel) }
            }
        }
    }
    webView.loadHTMLString(longHTML(title: "TransferTitle"), baseURL: URL(string: "https://spike.example/t"))
default:
    log("unknown mode"); exit(2)
}

DispatchQueue.main.asyncAfter(deadline: .now() + 40) { log("TIMEOUT"); exit(3) }
app.run()
