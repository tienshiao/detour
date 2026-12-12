---
type: Feature
title: Printing
description: "File › Print… (⌘P) and a page's own window.print() (TASK-416): which page is printed (the Peek in front, else the focused pane), when Print is enabled, what window.print() gets in a background tab, an iframe or a loop (nothing, the frame, a back-off), the sheet and the once-only WebKit handler, the panel's own 'Print headers and footers' section (off in AppKit with no stock control; who draws the title, date, address and page number), and the WebKit/AppKit behaviour measured on macOS 26 that shaped it (run() never returns, didRun arrives off the main thread, a shown panel ignores a save-to-file disposition)."
resource: ../../Detour/Browser/Printing/PagePrinter.swift
tags: [printing, webkit, menus, commands]
status: stable
generated: { by: claude-code/claude-opus-5-5, at: 2026-11-24T12:00:00Z }
sources:
  - id: printer
    resource: ../../Detour/Browser/Printing/PagePrinter.swift
    title: PagePrinter.swift (the operation, the sheet runner, header and footer, ScriptPrint, OnceCallback)
  - id: accessory
    resource: ../../Detour/Browser/Printing/PrintOptionsAccessory.swift
    title: PrintOptionsAccessory.swift (the panel's "Print headers and footers" section)
  - id: rules
    resource: ../../Detour/Browser/Printing/PagePrintRules.swift
    title: PagePrintRules.swift (target, enablement, window.print() decision, ScriptPrintThrottle)
  - id: window
    resource: ../../Detour/Browser/Window/BrowserWindowController+Printing.swift
    title: BrowserWindowController+Printing.swift
  - id: quick-detour
    resource: ../../Detour/Browser/QuickDetour/QuickDetourWindowController+Printing.swift
    title: QuickDetourWindowController+Printing.swift
  - id: spike
    resource: ../../docs/harness/task416/print-spike.swift
    title: "TASK-416 spike: a standalone WKWebView printing to PDF, window.print() callbacks, a moved web view (macOS 26, 2026-11-24)"
  - id: task-416
    resource: backlog:TASK-416
    title: "Printing: print the current page (File > Print…, Cmd+P, and window.print())"
---

# What it does

**File › Print…** (⌘P, customizable in Settings › Shortcuts, offered by the
command palette as "Print…") opens the standard macOS print panel as a
sheet on the window. The panel's PDF menu saves a PDF. What is printed:

- the **Peek** in front, when one is up;
- else the **selected tab**, which in a split is the focused pane only;
- in a Quick Detour or quarantine window, its page.

With the **Quick Detour launcher** in front, Print is disabled and does
nothing: the launcher's panel answers every browser-window command with an
empty method so none falls through to the browser window behind it
(TASK-348), and `printPage:` shipped in 0.6.0 without one, so ⌘P there
opened a print panel on that window (TASK-424, fixed in 0.6.1). A command
added to the registry needs its method in `QuickDetourLauncherPanel`;
`QuickDetourLauncherTests` fails until it has one, and
`MainMenuCharacterizationTests` until the menu's golden lists the item.

The printout is the whole page, every page of it, not the visible part.
The panel has a **Detour** section with one option, **Print headers and
footers**, on until someone turns it off and then remembered (defaults key
`PrintHeadersAndFooters`, in the data directory's defaults). With it on, a
page shows its title at the top left and the date at the top right (both
AppKit's), its address at the bottom left (Detour's) and "Page n of m" at the
bottom right (AppKit's); the panel's preview follows the checkbox. Save as
PDF proposes the page title as the file name. The title is used as it is,
"/" and ":" included, because the same job title is what AppKit prints in the
header; an earlier clean-up for file names ("10:30" to "10-30") showed up on
paper.

Print is disabled when there is nothing to print: no tab selected, a tab
that has not committed a page yet (still loading its first page, or failed
before anything loaded), or a sheet already up on the window (a print panel,
a JavaScript alert, a file chooser).

A page's own **`window.print()`** opens the same panel as a sheet, for the
page that asked. The page's script waits while the panel is up (as in
Safari), and continues when it closes.

# How it works

## The command

`BrowserCommands.printPage` (`page.print`), action `printPage(_:)` on both
window controllers, rule `CommandContext.canPrintPage`. The action is not
AppKit's `print:`: `NSView` (and so `WKWebView`) answers that selector, and
the page's web view, ahead of the controller in the responder chain, would
take it.

In a browser window `printPage` calls `ensureOwnsWebView()` first, as Reload
does, so a window showing the tab as a snapshot takes the live web view and
prints it; the snapshot image is never printed. "Has a page" is WebKit's
private `_committedURL` (set exactly at the first commit): `url` is the
provisional address during the first load, and a page loaded from a string
has no back-forward item, so neither of those can tell.

## The operation and the sheet

`PagePrinter.operation(for:frame:)` builds the operation from the web view
(`printOperation(with:)`, or the private `_printOperationWithPrintInfo:forFrame:`
for a frame), sets the printing view's frame to the web view's bounds (it
starts at zero) and the job title. `PagePrinter.run(_:in:showsPanel:completion:)`
runs it with `runModal(for:delegate:didRun:contextInfo:)`; the panel is a
sheet. `PagePrinter.presenter` is the seam: production shows the panel,
tests print to a file without one.

## window.print()

WebKit sends it to the UI delegate's private
`_webView:printFrame:pdfFirstPageSize:completionHandler:` (never the older
two-argument method, measured), on the main thread, as a synchronous call:
the page and any `evaluateJavaScript` on it wait until the handler runs. An
iframe's `print()` passes that frame's handle, and Detour prints that frame
only.

The decision is `PagePrintRules.scriptPrintDecision`, in this order:

| Refusal | When |
|---|---|
| `notShown` | The page is not one this window shows live right now: a background or unselected tab, a pane another window hosts. Its web view keeps this window as UI delegate after it was shown, so the call does arrive. |
| `windowNotVisible` | The window is hidden or minimized, or Detour is hidden. |
| `sheetUp` | A sheet is already up on the window. |
| `throttled` | `ScriptPrintThrottle` says wait. |

A refused call returns at once with no panel; no tab is selected and no
window is brought forward. "Live" means the Peek while one is up (the page
behind it is covered and cannot open a panel), else every pane of the
selected tab's split the window hosts.

`ScriptPrintThrottle` (app-wide, keyed by tab and site, so a tab keeps it
across windows and a tab that goes to another site starts afresh; records
are dropped after a quiet minute): one panel per page at a time; after a page's own panel closes its
next `window.print()` is refused for 1 s, doubling with each panel that
follows the last within 60 s, up to 32 s; a quiet minute starts again at 1 s.
File › Print is never throttled.

`ScriptPrint.handle` calls WebKit's handler **exactly once**: when the panel
closes, at once when refused, when the window closes under the sheet (a
`willClose` observer, as AppKit is not known to report the operation's end
then), or, through `OnceCallback`'s deinit, when the presenter drops its
completion. The observer holds the callback weakly; holding it strongly kept
it alive and left a page whose completion was dropped frozen in `print()`
(caught by a test). A handler WebKit gets back uncalled
raises `NSInternalInconsistencyException` and crashes the app (measured).
While the panel is up the tab is marked as waiting on a script dialog
(`scriptDialogDidBegin`/`End`), so the frozen page is not taken for an
unresponsive web process (TASK-176).

## Header and footer

AppKit's `headerAndFooter` print setting is **off by default** and the stock
print panel has **no control** for it (read through Accessibility on
2026-12-12: Copies, Pages, Double-sided, Media & Quality, Layout, Paper
Handling, Watermark, Printer Info). Until `PrintOptionsAccessory` existed,
the title and address never reached paper; the tests passed only because
their presenter forced the setting on. Safari has the same checkbox for the
same reason.

- **The section.** `PagePrinter.operation(for:)` sets `headerAndFooter`
  from the remembered choice and adds a `PrintOptionsAccessory` to the
  operation's `printPanel`. The panel hands the accessory the operation's
  `NSPrintInfo` as `representedObject`; the checkbox writes that object's
  setting. `keyPathsForValuesAffectingPreview` returns
  `printsHeadersAndFooters`, so the preview redraws on a click, and
  `localizedSummaryItems` ("Headers and Footers: On/Off") follows the same
  key path.
- **Sizing.** The panel sizes the section's rounded group from the
  accessory view's **frame**, not its constraints, and does not stretch it
  to the column: a view left at a zero frame got a group a few points tall
  with the checkbox spilling over its edge. `loadView` sets the frame to the
  constraints' `fittingSize`; the group is as wide as the checkbox, not the
  column (`autoresizingMask` changed nothing).
- **Who draws what.** With the setting on, **AppKit draws the job title
  (top left), the date (top right) and "Page n of m" (bottom right)** by
  itself. The address comes only from the UI delegate's private
  `_webViewFooterHeight:` and `_webView:drawFooterInRect:forPageWithTitle:URL:`;
  WebKit asks for the height when the operation is made, before the panel's
  options exist, and adds it to the bottom margin, so it is a constant 14 pt,
  and the draw method draws only while `NSPrintOperation.current`'s setting
  is on, in black whatever the app's appearance. Detour used to draw the
  title in WebKit's header too, and the PDF then carried it twice; there is
  no header of Detour's own.

# Edge cases

- **A web view moved to another window while its print sheet is up** (the
  other window became key and claimed the tab): the operation still
  completed (spike, `transfer` mode). Nothing blocks the transfer.
- **Two `window.print()` in a row** in one script: WebKit serialises them;
  the second arrives after the first panel closes and is throttled.
- **Extension popups and options pages** do not print: their UI delegate
  does not implement the print callback, and WebKit then returns from
  `print()` at once.
- **Private windows** print like any other; printing writes nothing to
  history or the session database (the file the user saves is theirs).
  `testPrintingFromAPrivateWindowWritesNothingToTheSessionOrHistory` reads
  the session database connection's `totalChangesCount` before and after a
  menu print and a `window.print()`, past the 1 s save delay; a Print made to
  schedule a save fails it (5 rows written).

# Platform behaviour measured (macOS 26, 2026-11-24)

- `NSPrintOperation.run()` on a web view's operation **never returns** and
  writes an ever-growing file (160 MB in 45 s). Only `runModal(for:…)` works.
- `runModal`'s `didRun` callback arrives on a **secondary thread** when the
  panel is not shown; a main-actor delegate traps there. `SheetRunner` is
  nonisolated and hands the result to the main actor.
- Printing to a file without a panel works with the screen locked.
- **Save as PDF and a title with "/" or ":"** (2026-12-12): the save sheet
  proposes "Meeting at 10/30 / Notes" for the job title "Meeting at 10:30 /
  Notes" (a colon's usual Finder display) and puts the unchanged title in
  the PDF's Title field. No clean-up is needed for the file name.
- A **shown** print panel ignores a save-to-file `jobDisposition` and prints
  to the default printer when its Print button is pressed. Tests and runtime
  checks use the panel-less path, and dismiss a shown panel with Cancel.

# Tests

- `PagePrintRulesTests`: target, enablement, the `window.print()` decision
  and its order, the throttle (one at a time, doubling to 32 s, quiet reset
  and pruning, another site starts afresh), the job title.
- `PagePrintingWindowTests` (real browser window, printed to PDF files
  without a panel): enabled only once a page committed; whole page with
  title and address and the title as job name, in a Private window with no
  history, the title exactly once and the address once; with headers and
  footers turned off, neither; disabled under a sheet; a split prints the focused pane; a Peek
  prints the Peek; a PDF in a tab prints all its pages; the History page
  prints; `window.print()` opens one panel and the page waits for it; an
  unselected tab's call does nothing and switches nothing; with a Peek up the
  page behind cannot open a panel; repeated calls are throttled while ⌘P is
  not; an iframe prints its frame; closing the window under the panel and a
  dropped completion both release the page.
- `PrintOptionsAccessoryTests`: on by default and remembered in injected
  defaults; the checkbox reads and writes the panel's print info and resyncs
  on a new one; the view's frame holds the checkbox; the preview and summary
  key paths notify on a click; an operation for a loaded page carries the
  choice and the section, and the shared print info is not changed. (An
  operation for a web view that never loaded a page comes back without
  either; Print is disabled there.)
- `QuickDetourWindowTests.testPrintAndWindowPrintReachItsPage`.
- `WebKitDelegateReachabilityTests.testEveryPageWindowTakesThePrintCallbacks`,
  `BrowserCommandRegistryTests` (the shipped command IDs).

Not covered by tests: the real panel and sheet, the appearance of the
header and footer on paper, and moving the web view during a shown panel
inside the app. The panel and sheet were checked at runtime on 2026-12-12
(menu and ⌘P, Save as PDF offered, `window.print()` from a page, a loop, a
background tab and an iframe, a snapshot window, a PDF tab, History, the
Shortcuts row, dark mode); the panel was dismissed only through
Accessibility, pressing the button titled Cancel. The Detour section was
checked the same way: on by default, the preview gaining and losing the
header and footer as the checkbox (pressed through Accessibility) changed,
the choice kept across a relaunch, the group holding the checkbox in light
and dark.

# Related

- [Web view ownership](../architecture/webview-ownership.md) - why Print claims the web view first.
- [Keyboard shortcuts](./keyboard-shortcuts.md) - where ⌘P is defined and rebound.
- [Unresponsive web process](../platform/unresponsive-web-process.md) - why a page waiting on the panel is marked as in a dialog.
