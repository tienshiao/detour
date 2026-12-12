---
id: TASK-416
title: 'Printing: print the current page (File > Print…, Cmd+P, and window.print())'
status: Done
assignee:
  - '@claude'
created_date: '2026-11-20T05:52:00Z'
updated_date: '2026-12-12T09:09:00Z'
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
- [x] #1 File menu has Print… (Cmd+P) that opens the standard macOS print panel for the selected tab, and the panel offers Save as PDF; the shortcut appears in the customizable shortcuts list in Settings
- [x] #2 The printout is the whole page content (all pages, not only the visible viewport), with the page title and URL available for the header and footer
- [x] #3 In a split, Print prints the focused pane only
- [x] #4 Print works in a window that shows the tab as a snapshot (does not own its web view), or the item is disabled there; it never prints a blank page or the snapshot image
- [x] #5 A page calling window.print() opens the print panel for that tab, as a sheet on the window showing it; a call from a background tab, an unselected tab or an iframe is handled deliberately (decision recorded in the task), and repeated calls cannot stack panels or loop
- [x] #6 Print is disabled when there is nothing to print (no tab selected, a tab that has not loaded, the new-tab state)
- [x] #7 A PDF opened in a tab and a detour:// internal page (History) print correctly
- [x] #8 Printing from a Private window works and writes nothing to history or the session database
- [x] #9 Rules with logic (which tab or pane is printed, enable/disable state, window.print() handling) have tests; the print panel and output are checked at runtime with /verify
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

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Implemented (commit 748087cc on branch task-416): registry command page.print (⌘P, File menu, palette, Settings > Shortcuts via the registry); PagePrintRules (target, enablement, window.print() decision) + ScriptPrintThrottle (per tab and site, 1 s doubling to 32 s, quiet-minute reset/prune); PagePrinter (operation, sheet runner, header/footer), ScriptPrint (once-only WebKit handler, window-close observer, scriptDialogDidBegin/End); BrowserWindowController+Printing and QuickDetourWindowController+Printing. Extension popups: no print (WebKit returns from print() at once). Spike kept in docs/harness/task416 (its panel mode presses Cancel). Wiki: features/printing.md.

Decisions (AC #5): window.print() opens the panel only for a page the window shows live (the Peek while one is up, else the split panes it hosts) in a visible window with no sheet; a background/unselected tab, a hidden window or a covered page get nothing (the call returns at once, no tab switch). An iframe's print() prints that frame. One panel per page; back-off after each page-opened panel. AC #4: Print takes the web view first (ensureOwnsWebView), so a snapshot window prints the live page.

Review (/code-review medium f88e3e92..09f88e59 --fix): 6 findings, all addressed — job-title fallback for data:/about: URLs, a misplaced test doc comment, the page behind a Peek could open a panel (now only the Peek), a window closed under the sheet could leave the page frozen (willClose observer, weakly held — a strong hold hung the dropped-completion test), throttle keyed by tab+site with pruning, hasDocument fallback without isLoading.

Tests (all pass, 0 print jobs in lpstat before/after every run): PagePrintRulesTests 8, PagePrintingWindowTests 14, QuickDetourWindowTests 17 (1 new), WebKitDelegateReachabilityTests 4 (1 new), BrowserCommandRegistryTests 23, ShortcutConflictTests/ShortcutMenuTests/ShortcutsSettingsPaneTests/ShortcutBindingStoreTests/PaletteCommandsTests (19+22+10+22+44), PeekWindowCommandsTests 6, PaletteCommandWindowTests 9, BackForwardResponderTests 4.

Incident: the spike's panel mode pressed Print once and sent a real job (#98) to the Brother printer at 03:19:55; cancelled within a minute. Tests and verify never press Print.

PENDING (needs an unlocked screen): /verify of the real sheet (File menu item, ⌘P, Save as PDF offered — dismissed with Cancel only), window.print() from a page, Shortcuts pane row, dark mode.

2026-12-12: rebased onto main c33497f2 (only conflict: wiki/log.md, both entries kept) and fast-forwarded into main (2197622f, faa6fb60), not pushed. Before the merge, on the rebased tree (own DerivedData): PagePrintRulesTests, PagePrintingWindowTests, QuickDetourWindowTests, WebKitDelegateReachabilityTests, BrowserCommandRegistryTests, ShortcutConflictTests, ShortcutMenuTests, ShortcutsSettingsPaneTests, ShortcutBindingStoreTests, PaletteCommandsTests, PeekWindowCommandsTests, PaletteCommandWindowTests, BackForwardResponderTests, plus the local-files suites that share Quick Detour and the link menu (LocalFileIntegrationTests, LocalFileLinkClickTests, LocalFileNavigationPolicyTests, OpenInQuickDetourMenuTests, QuickDetourExtensionTests): 258 tests, 0 failures; lpstat -o empty before and after. Job #98 (the spike's Nov 24 print) checked in CUPS: cancelled after 11 s, 0 impressions and 0 sheets completed. STILL PENDING (unlocked screen): the /verify pass listed above (real sheet from the menu and Cmd+P, Save as PDF offered, Cancel only; window.print() from a page; Shortcuts pane row; dark mode); ACs stay unchecked until then.

2026-12-12 runtime check (main code at faa6fb60, Debug build, isolated DetourVerify416, DETOUR_MCP=1, loopback fixture; screen unlocked throughout). The panel was read and dismissed only through Accessibility (AXPress on the button titled Cancel); Print was never pressed; lpstat -o empty before and after every step.
- #1: File > Print… disabled with no tab (menu_item_disabled); with a page, File > Print… and Cmd+P each open the standard panel as a sheet on the window; PDF menu lists Save as PDF…, Open in Preview, Save as Postscript…; Settings > Shortcuts lists 'Print… ⌘P' under File.
- #2 (partly): the 200-line fixture prints as All 10 Pages with the iframe in the preview (whole page, not the viewport). NOT MET at runtime: AppKit's headerAndFooter is nil (off) by default and Detour's panel has no 'Print headers and footers' option (Accessibility dump: Copies, Pages, Double-sided, Media & Quality, Layout, Paper Handling, Watermark, Printer Info; no app section), so the title and address are never drawn on a real printout. The delegate drawing works only when the setting is forced on (tests). Needs a print panel accessory (as Safari has) or a decision to drop it.
- #3: covered by PagePrintingWindowTests.testInASplitPrintPrintsTheFocusedPane (real web views, printed to PDF); not repeated at runtime.
- #4: second window selecting the tab showed it as a snapshot (hit_test NSImageView); Cmd+P there opened the sheet on that window with All 10 Pages of the live page, and the window then hosted the BrowserWebView.
- #5: the page's own button (window.print()) opens the sheet and the page resumes after Cancel; a loop of 5 print() calls after a quiet minute gave one panel (first call blocked 2282 ms until Cancel, the other four returned in 0 ms with no panel); print() from a background tab returned in 1 ms, no panel, no tab switch; an iframe's print() opened 'Page 1 of 1' with only the frame; Cmd+P while the sheet was up is disabled.
- #6: disabled with no tab and while a sheet is up (runtime); not-yet-loaded tab by PagePrintingWindowTests.testPrintIsEnabledOnlyOnceThePageHasLoaded.
- #7: a 3-page PDF in a tab: All 3 Pages; detour://history: Page 1 of 1 with the list in the preview.
- #8 left open: PagePrintingWindowTests prints from Private windows and checks history stays empty; the session database is not checked by a test or at runtime.
- #9: rules covered by tests (258 passed on the rebased tree); panel and preview checked at runtime in light and dark appearance.

2026-12-12, gap #2 closed (e3093734): PrintOptionsAccessory adds a Detour section to the print panel with 'Print headers and footers' (on by default, remembered under PrintHeadersAndFooters in the data directory's defaults; preview and summary follow the checkbox). Found on the way: with the setting on, AppKit itself draws the job title + date at the top and 'Page n of m' at the bottom, so Detour's own title header printed the title twice (PDF text: 'Whole Title' at y=755 twice); the header methods were removed, the address footer stays. Review (/code-review medium): 1 finding, the job title was cleaned up for file names ('10:30' -> '10-30') and that is now what the header prints; per the user's choice the title is used as it is: the real Save as PDF sheet, opened through Accessibility and cancelled, proposed 'Meeting at 10/30 / Notes' (a colon's Finder display) with the real title in the PDF's Title field, so no clean-up is needed. Also: the panel sizes an accessory's group from the view's frame, not its constraints (the user saw the checkbox spill out of a too-short group; fixed by setting the frame to fittingSize; the group is as wide as the checkbox, the panel does not stretch it).
Tests: PrintOptionsAccessoryTests 4 (new), PagePrintingWindowTests 17 (2 new: headers off prints no title or address; the header shows '10:30 / Notes' as it is; the whole-page test now runs through the real default, not a forced setting, and checks the title and address appear once), PagePrintRulesTests 8, plus the command/shortcut/palette/Peek/Quick Detour/local-files suites: 254 tests, 0 failures; lpstat -o empty before and after.
Runtime (Debug build, isolated DetourVerify416b, panel handled only through Accessibility, Print never pressed, queue empty after every step): the Detour section with the checkbox on by default; unticking removes title/date/address/page number from the preview, ticking brings them back with the title once; the choice survived a relaunch; the group holds the checkbox in light and dark; Save as PDF sheet as above.
Still open: #8 (Private window: history checked by tests, session database not checked).

2026-12-12, #8 (885d223b): PagePrintingWindowTests.testPrintingFromAPrivateWindowWritesNothingToTheSessionOrHistory prints from a Private window by the menu and by window.print() and reads the session database connection's totalChangesCount before and after (past the 1 s save delay, with a quiet-period precondition), checks no row for the Private space or tab, and history empty. Seen failing first against a deliberate mutation (Print calling store.scheduleSave(): 15 vs 10 rows), mutation reverted. PagePrintingWindowTests 17 + PrintOptionsAccessoryTests 4 + PagePrintRulesTests 8: 29/0.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
File › Print… (⌘P, in the command palette and Settings › Shortcuts) and a page's own window.print() open the standard macOS print panel as a sheet for the Peek in front, else the selected tab (the focused pane in a split); a snapshot window takes the live web view first. window.print() opens a panel only for a page the window shows live, one at a time, with a back-off (1 s doubling to 32 s); background tabs, hidden windows and covered pages get nothing; an iframe prints its frame; WebKit's handler is called exactly once on every path. The panel has a Detour section, 'Print headers and footers' (on by default, remembered): AppKit then prints the title and date at the top and the page number at the bottom, Detour the address. The job title is the page title as it is.

Verification: the printing and related suites (254 tests, 0 failures) plus a Private-window test that fails against a deliberate session write; runtime checks in an isolated Debug build of the real panel (menu, ⌘P, Save as PDF offered, window.print() cases, iframe, snapshot window, PDF tab, History, the Shortcuts row, light and dark, the headers-and-footers checkbox and its preview, the choice kept across relaunch, the Save as PDF name for a title with / and :). The panel was dismissed only through Accessibility's Cancel; Print was never pressed after the Nov 24 spike incident (job #98, cancelled after 11 s, 0 sheets).

Not verified: printing on paper (by design), a signed Release build. Left as is: the Detour section's group is as wide as its checkbox (the panel does not stretch accessory views).
<!-- SECTION:FINAL_SUMMARY:END -->
