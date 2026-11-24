---
id: TASK-416
title: 'Printing: print the current page (File > Print…, Cmd+P, and window.print())'
status: In Progress
assignee:
  - '@claude'
created_date: '2026-11-20T05:52:00Z'
updated_date: '2026-11-24T11:21:00Z'
labels:
  - printing
  - feature
  - menus
dependencies: []
priority: medium
ordinal: 497000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Detour has no printing at all today: there is no Print item in the File menu, Cmd+P does nothing, and a page that calls `window.print()` (receipts, boarding passes, tickets, "printable version" buttons) gets no response, so users have to open the page in another browser to print or save it as a PDF. WKWebView only prints when the app drives it, so this has to be built. Things that are easy to get wrong in this app: a tab can be shown in a window that does not own its web view (another window shows a snapshot), a split shows two panes and only the focused pane is `selectedTabID`, internal detour:// pages and PDFs viewed in a tab are web views too, and Private windows must not leave anything behind. The `printing`/`printerProvider` extension APIs are out of scope.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 File menu has Print… (Cmd+P) that opens the standard macOS print panel for the selected tab, and the panel offers Save as PDF; the shortcut appears in the customizable shortcuts list in Settings
- [ ] #2 The printout is the whole page content (all pages, not only the visible viewport), with the page title and URL available for the header and footer
- [ ] #3 In a split, Print prints the focused pane only
- [ ] #4 Print works in a window that shows the tab as a snapshot (does not own its web view), or the item is disabled there; it never prints a blank page or the snapshot image
- [ ] #5 A page calling window.print() opens the print panel for that tab, as a sheet on the window showing it; a call from a background tab, an unselected tab or an iframe is handled deliberately (decision recorded in the task), and repeated calls cannot stack panels or loop
- [ ] #6 Print is disabled when there is nothing to print (no tab selected, a tab that has not loaded, the new-tab state)
- [ ] #7 A PDF opened in a tab and a detour:// internal page (History) print correctly
- [ ] #8 Printing from a Private window works and writes nothing to history or the session database
- [ ] #9 Rules with logic (which tab or pane is printed, enable/disable state, window.print() handling) have tests; the print panel and output are checked at runtime with /verify
<!-- AC:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Spike findings (standalone WKWebView, macOS 26, docs/harness/task416/print-spike.swift):
- `printOperation(with:)` + `run()` hangs and writes an ever-growing PDF (160 MB in 45 s): never use run(). `runModal(for:window,…)` works, panel-less too, and paints/prints with the screen locked (15 pages, whole page).
- window.print() calls only `_webView:printFrame:pdfFirstPageSize:completionHandler:` (not the 2-arg one), on the main thread, as a sync IPC: the page's script and evaluateJavaScript block until the handler runs. An iframe's print() passes the child frame's handle. Two calls back to back are serialised by WebKit. A dropped handler throws NSInternalInconsistencyException (crash), so it must be called exactly once on every path.
- AppKit draws date (top right) and "Page n of m" (bottom right) when "Print headers and footers" is on; title and URL come only from the UI delegate's `_webViewHeaderHeight:`/`_webView:drawHeaderInRect:forPageWithTitle:URL:` and footer twins, drawn inside the margins. jobTitle is empty by default (it is the Save as PDF file name).
- A PDF loaded in the web view prints through the same path (15 of 15 pages).
- Moving the web view to another window while the print sheet is up did not break the job.
- A shown print panel resets a save-to-PDF disposition to the default printer: spikes/tests/verify never press Print.

Plan:
1. Command `page.print` "Print…" ⌘P in the registry (File menu, after Import from Arc's separator group), responder .windowController(.every), action `printPage(_:)` (not `print:`, which NSView/WKWebView answer), rule = new CommandContext fact `canPrintPage`. Settings > Shortcuts and the palette pick it up from the registry.
2. Pure rules in Detour/Browser/Printing/PagePrintRules.swift: which page the menu prints (presented Peek, else the selected tab = focused pane), whether it can print (a page with a committed URL, not the empty state, no print sheet already up in the window), and the script-print decision: allowed only from a web view this window shows live right now (focused pane, the other split pane, the presented Peek) in a visible window, with no sheet attached, and passing ScriptPrintThrottle (one panel per tab at a time; after a script-initiated panel closes, the next script call from that tab waits 1 s, doubling per consecutive call up to 32 s, reset after 60 s quiet; injected clock). Menu/⌘P is never throttled. Everything else (background tab, unselected tab, hidden window, extension popup) returns at once with no panel and no tab switch.
3. PagePrinter (new file): builds the NSPrintOperation from the web view (whole page; iframe call prints that frame via `_printOperationWithPrintInfo:forFrame:`), jobTitle = page title, runs it as a sheet with `runModal(for:)`; a once-only completion wrapper (also fired from deinit) guarantees the WebKit handler; tab.scriptDialogDidBegin/End around a script print so the unresponsive-process detector (TASK-176) ignores the frozen page. The presenter is injectable so tests print panel-less to a PDF file.
4. BrowserWindowController+Printing.swift (new file, keeps BrowserWindowController.swift untouched): printPage(_:) calls ensureOwnsWebView() first (as reload does), so a snapshot window prints the live page, never the snapshot; canPrintPage; the private print delegate + header/footer delegate methods. QuickDetourWindowController gets the same through the shared helper. ExtensionPopoverController: deliberately no print (WebKit's default completes the call).
5. Header/footer: title in the header, URL in the footer, only while the panel's headers-and-footers option is on.
6. Tests: PagePrintRulesTests (target, enablement, script decision, throttle with fake clock), PagePrinterTests with real web views printing panel-less to PDF (page count > 1 for a long page, frame print, internal page, PDF in tab, a Private window leaves history and session DB untouched, completion called exactly once on refuse/finish/tab close), registry/shortcut tests updated, WebKitDelegateReachabilityTests rows for the private selectors on both window controllers.
7. /verify (needs an unlocked screen): menu and ⌘P sheet, Save as PDF offered (dismiss with Cancel only), window.print() from a page, split, Peek, second window, dark mode; wiki page features/printing.md + log.
<!-- SECTION:PLAN:END -->
