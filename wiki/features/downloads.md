---
type: Feature
title: Downloads
description: "How a navigation becomes a download, what DownloadManager tracks and persists, how a Private window's downloads are kept apart and cancelled when it closes, the sidebar popover and badge, the rows' file-type icons that drag the file into other apps, the fly-to-button animation, and the CRX path that reuses the list."
tags: [downloads, webkit, navigation, persistence, incognito, drag-and-drop]
status: stable
generated: { by: claude-code/claude-opus-5-5, at: 2026-11-16T05:16:00Z }
sources:
  - id: manager
    resource: ../../Detour/Browser/Downloads/DownloadManager.swift
    title: DownloadManager.swift (DownloadItem, DownloadManager, WKDownloadDelegate)
  - id: popover
    resource: ../../Detour/Browser/Downloads/DownloadPopoverViewController.swift
    title: DownloadPopoverViewController.swift
  - id: cell
    resource: ../../Detour/Browser/Downloads/DownloadCellView.swift
    title: DownloadCellView.swift
  - id: proxy-icon
    resource: ../../Detour/Browser/Downloads/DownloadProxyIcon.swift
    title: DownloadProxyIcon.swift (the icon and drag rule, DownloadRowClick, DownloadFileActions, the icon cache)
  - id: proxy-icon-view
    resource: ../../Detour/Browser/Downloads/DownloadProxyIconView.swift
    title: DownloadProxyIconView.swift (the icon view and drag source)
  - id: proxy-icon-tests
    resource: ../../DetourTests/DownloadProxyIconTests.swift
    title: DownloadProxyIconTests.swift
  - id: task-418
    resource: backlog:TASK-418
    title: Downloads file-type proxy icons in the popover that drag the downloaded file into other apps
  - id: task-418-harness
    resource: ../../docs/harness/task418/README.md
    title: TASK-418 runtime harness (probe, locked-screen checks, real-drag runbook)
  - id: animation
    resource: ../../Detour/Browser/Downloads/DownloadAnimation.swift
    title: DownloadAnimation.swift
  - id: toss
    resource: ../../Detour/Browser/Shared/Toss.swift
    title: Toss.swift (TossPath, TossFlight, SpringCatch; shared with the space editor)
  - id: task-324
    resource: backlog:TASK-324
    title: The download animation starts at the triggering click and shares the space editor's toss; Download Linked File fixed
  - id: navigation
    resource: ../../Detour/Browser/Window/BrowserWindowController+Navigation.swift
    title: BrowserWindowController+Navigation.swift (download policy, CRX interception)
  - id: database
    resource: ../../Detour/Storage/Database.swift
    title: Database.swift (download table)
  - id: app-delegate
    resource: ../../Detour/App/AppDelegate.swift
    title: AppDelegate.swift (applicationWillTerminate flushes the pending save)
  - id: manager-tests
    resource: ../../DetourTests/DownloadManagerTests.swift
    title: DownloadManagerTests.swift
  - id: task-143
    resource: backlog:TASK-143
    title: completedAt is set once and a pending save is flushed at quit
  - id: tabstore
    resource: ../../Detour/Browser/TabStore.swift
    title: TabStore.swift (removeIncognitoSpace)
  - id: task-148
    resource: backlog:TASK-148
    title: Private window downloads are not saved and are listed only in their window
  - id: close-policy
    resource: ../../Detour/Browser/Downloads/PrivateDownloadClosePolicy.swift
    title: PrivateDownloadClosePolicy.swift
  - id: task-205
    resource: backlog:TASK-205
    title: Routed and new-tab clicks that turn into downloads leave an empty tab
  - id: task-156
    resource: backlog:TASK-156
    title: A Private window's download still running when the window closes is cancelled, after asking
  - id: transfer-tests
    resource: ../../DetourTests/PrivateDownloadTransferTests.swift
    title: PrivateDownloadTransferTests.swift (a real WKDownload against a slow loopback server)
  - id: close-tests
    resource: ../../DetourTests/PrivateDownloadClosePolicyTests.swift
    title: PrivateDownloadClosePolicyTests.swift (the rule, and the window's question)
---

# What it does

Files a page cannot display, responses sent as attachments, and links the user
chose to download are saved to `~/Downloads`. A download button in the
sidebar's bottom bar shows a badge while anything is in flight and opens a
popover listing downloads, newest first, with cancel, reveal in Finder, remove
and "clear completed". Finished and failed downloads survive a relaunch.
Each row shows its file's icon; dragging the icon of a finished download
copies the file into another app (a Finder folder, Mail, a page's file
input), and a click on the row opens it.

A [Private window](../architecture/incognito.md) has its own list: its
downloads appear only in its own popover and badge, are never saved, and leave
the list when the window closes. The files of finished downloads stay in
`~/Downloads`. A download still running when the window closes is cancelled
and its partial file removed; the window asks first.

# How it works

## What turns a navigation into a download

The rule is `BrowserWindowController`'s navigation delegate's, and
`BrowserTab`'s own delegate and the Quick Detour window apply the same rows:

| Where | Condition | Policy |
|---|---|---|
| `decidePolicyFor navigationAction` | `navigationAction.shouldPerformDownload` | `.download` |
| `decidePolicyFor navigationResponse` | `!navigationResponse.canShowMIMEType` | `.download` |
| same | `Content-Disposition` starts with `attachment` | `.download` |
| same | MIME type `application/x-chrome-extension`, or the URL's last path component ends in `.crx` | `.cancel`, then the CRX path below |

The response rows are `BrowserWindowController.responseHandling(for:)`,
shared since TASK-205 with `BrowserTab`'s own navigation delegate, the one a
tab's web view has until a window claims it (a background tab). Before, that
delegate had no response policy, WebKit's default showed what it could and
dropped the rest, and a Cmd+click on a download link **downloaded nothing**:
the background tab stayed with its URL as its title (measured 2026-10-28 with
a loopback attachment).[^task-205]

WebKit then calls `navigationAction(_:didBecome:)` or
`navigationResponse(_:didBecome:)`. Both set the `WKDownload`'s delegate to
`DownloadManager.shared`, call `handleNewDownload(_:sourceURL:scope:)` with
the window's `downloadScope` and trigger the animation. In a tab no window
has claimed the scope is its space's (a Private space's own list) and there
is no animation.

**Download Linked File and Download Image** (the page's context menu) are
not navigations. WebKit reports them only through
`WKNavigationDelegatePrivate`'s `_webView:contextMenuDidCreateDownload:`
(macOS 12+). Until TASK-324 Detour did not implement it, so the download had
no taker and nothing was saved; the window, `BrowserTab` and Quick Detour now
handle it like the `didBecome` callbacks (source URL from
`download.originalRequest`), except that a context-menu download never
closes the tab it came from (`DownloadOpenedTab` is for navigations). `WebKitDelegateReachabilityTests` checks all
three still respond to it.[^task-324]

## A tab opened for a download closes

A tab whose **first** navigation becomes a download is left empty: nothing
committed, the URL as its title. That is a Cmd+click or `target=_blank` tab,
a routed link's tab, a typed URL's new tab. Since TASK-205 it closes once the
download has started (`DownloadOpenedTab`, the rule
`DownloadOpenedTabPolicy.closesTab`):

- only a **normal** tab, never a pinned entry's or favourite's backing tab
  (a Quick Detour's or a Peek's is in no space's list either);
- only a tab with **nothing in its back-forward list**: a tab showing a page
  stays on it, and a restored tab has its session there;
- a turn of the main queue later, with no closed-tab record or undo (there
  is no page to reopen). The selection follows the usual close rule, so the
  opener is selected again. The download goes on: `DownloadManager` holds the
  `WKDownload`, and WebKit does not stop it with its web view.

A routed link also puts back what it changed; see
[Link placement](./link-routing-placement.md#a-routed-link-that-is-a-download).

The order inside the action policy matters. An **Option-click** on a link is
handled earlier (it opens the link in a split pane), and that branch must stay
before the `shouldPerformDownload` check: WebKit sets that flag for
Alt-clicked links, Safari's Option-click-downloads convention, which Detour
retires. The context menu's "Download Linked File" downloads (through the
private callback above, since TASK-324). See
[split tabs hosting](../tabs/split-tabs-hosting.md).

## DownloadManager

A singleton holding `items: [DownloadItem]`, newest first, with weak observers
through `DownloadManagerObserver` (add / update / remove), the same pattern as
`TabStoreObserver`. `items` holds every window's downloads; a window reads
its own through `items(in:)` (see [Private windows](#private-windows)). It is
also the `WKDownloadDelegate`:

- `decideDestinationUsing` picks `<downloadsDirectory>/<suggestedFilename>`
  (`downloadsDirectory` is the user's Downloads folder; a test with a real
  download points it at a temporary directory) and resolves a name clash as
  `name (1).ext`, `name (2).ext`, …; it then fills in the item's filename,
  destination and, when the response has a content length, `totalBytes`. For
  a download no listed item holds any more (cancelled, or dropped with its
  Private window, before WebKit asked) it returns nil, which cancels the
  download, so nothing untracked writes a file.
- `downloadDidFinish` and `didFailWithError` both call
  `downloadDidEnd(_:failure:)`, which sets `.completed` or `.failed(message)`.
  The `resumeData` WebKit offers is ignored: there is no resume.

`DownloadManager.shared` is built with `init(database:now:scheduler:)`: the
[session database](../architecture/session-database.md), a clock and the
function that schedules the debounced save. Tests pass an in-memory database,
a fixed clock and a scheduler they fire by hand, and end a manual item through
`downloadDidEnd` instead of a `WKDownload`.

A `DownloadItem` exposes `@Published` state, filename, byte counts and
`fractionCompleted`. For a `WKDownload` the numbers come from
`download.progress`; for a manual item they come from a `URLSessionTask`
(`observeURLSessionTask`, throttled to 100 ms). `totalBytes` is `-1` when
unknown, and the cell then shows an indeterminate bar.

## Persistence

`scheduleSave()` debounces one second, then writes every item that has ended
and whose scope is saved (`DownloadItem.isPersisted`) to the `download` table
of the [session database](../architecture/session-database.md). In-flight
downloads are never written, so there is nothing to resume after a relaunch,
and neither are a Private window's. On load, a
row whose state is anything other than `completed` or `cancelled` becomes
`.failed("Interrupted")`; a failure's own message is not persisted.
`removeDownload` and `clearCompleted(in:)` delete rows immediately.

- **Completion time.** `DownloadItem.completedAt` is set once, by
  `markCompleted(at:)`, when the download reaches `.completed`. Every save
  rewrites every finished item's row, and writes that stored time unchanged;
  `DownloadItem(record:)` loads it back. It is nil for a failed or cancelled
  download. Nothing in the UI shows it yet.
- **Quit inside the debounce.** `applicationWillTerminate` calls
  `flushPendingSave()`, which writes immediately when a debounced save is
  still waiting and does nothing otherwise. Without it a download that ended
  less than a second before quit was missing after the relaunch (TASK-143).

## Private windows

Every `DownloadItem` carries a `DownloadScope`, fixed when it is created:
`.normal`, or `.incognito(spaceID:)` for the Private window whose incognito
space has that id. The window supplies it
(`BrowserWindowController.downloadScope`) at the three places an item is
created. A Private [Quick Detour](./quick-detour.md) has no space: its
downloads carry its tab's id instead, the store's
`liveIncognitoDownloadScopeIDs` keeps them listed while the window is open,
and closing it drops them (`tabStoreDidCloseQuickDetour`); so does switching
it to another profile with its pill (`tabStoreDidReplaceQuickDetour`, after
asking about any still running, TASK-193.4). A normal Quick
Detour's are `.normal` (TASK-193.1). The Quick Detour window has no
downloads button: it says "Downloading …" in a toast. A
[quarantine](./quarantine.md)'s download (TASK-194) is asked about first, on
a sheet naming the file and the site, once WebKit asks where to save it
(`QuarantineDownloadGate`); only a yes creates the item, Private-scoped to
the quarantine's tab, and a no cancels it before anything is written. Three small functions on the scope hold the rules (TASK-148):

| Rule | Function | Result |
|---|---|---|
| Saved to the `download` table | `isPersisted` | `.normal` only. The debounced save and the termination flush both go through it; a Private state change does not even schedule a save. |
| Listed and badged in a window | `isListed(inWindowWith:)` | The scopes are equal. Normal windows share one list; each Private window sees only its own; a Private window does not list normal downloads. |
| Dropped when its window closes | `isOrphaned(liveIncognitoSpaceIDs:)` | A Private scope whose space no longer exists. |
| Cancelled when its window closes | `PrivateDownloadClosePolicy.cancels(downloadIn:isInFlight:closing:)` | A Private download still in flight, of the closing window, or of any Private window at quit. Never a normal download. |

`items(in:)`, `hasActiveDownloads(in:)` and `clearCompleted(in:)` apply the
listing rule, so "Clear" in one window never clears another's list, and
removing a Private item never touches the table.

**Window close.** `DownloadManager.shared` observes `TabStore.shared`
(`observeIncognitoSpaces(of:)`). `removeIncognitoSpace` sends
`tabStoreDidUpdateSpaces`, and the manager then drops every Private download
whose space is not among the store's incognito spaces
(`discardIncognitoDownloads(keeping:)`), reporting each as removed. One still
in flight is cancelled first (below).

### A download still running when the window closes

WebKit does not stop a download when the web view that started it goes away:
the `WKDownload` goes on transferring and writing for as long as something
retains it, on a non-persistent store too.[^task-156] Until TASK-156 the
manager kept such an item in an `unlistedItems` array, so a Private download
outlived its window with nothing to show it or stop it. The rule now is
Chrome's (`PrivateDownloadClosePolicy`, pure):

| Way the window goes | What happens |
|---|---|
| `performClose` (the close button, Close Window, Cmd+W with no tab selected) | `windowShouldClose` counts the window's in-flight downloads. None: it closes. Otherwise it asks "N downloads are in progress. Closing this Private window cancels them." Close Window cancels them (`cancelPrivateDownloads(closing: .window(scope))`) and closes; Continue Downloading keeps the window. |
| `close()` without the question (an extension's `windows.remove`) | Nobody is asked. `discardIncognitoDownloads` cancels what is in flight when the space goes. This is the backstop: every path that removes an incognito space ends here. |
| Quit | The quit confirmation adds "N downloads in Private windows are in progress and will be cancelled." Quit cancels them (`closing: .allWindows`) before the app terminates. |

Cancelling here also **removes the partial file**: WebKit leaves what a
cancelled `WKDownload` wrote where it wrote it.[^task-156] The file is
removed at once (at quit WebKit's reply to the cancel never arrives) and
again on that reply, for a file the network process created in between. Only
an in-flight `WKDownload` has a file to remove; a manual item (the CRX fetch)
has its `URLSessionTask` cancelled.

A normal download is never cancelled by a window closing: every normal window
lists it. The window's question is `confirmClosingWithPrivateDownloads`, a
closure whose default runs the alert, so tests answer it without a modal.

## Popover, badge, animation

- `TabSidebarViewController.downloadButton` asks the window controller to show
  `DownloadPopoverViewController` (320 × 300) anchored to the button. The
  popover is created with the window's scope and lists `items(in:)`.
- The popover and each `BrowserWindowController` observe the manager, which
  reports every window's downloads; each re-reads its own scope. The window
  only toggles the button's badge from `hasActiveDownloads(in:)`.
- The cell's single action button changes meaning with the state: cancel while
  downloading, reveal in Finder when completed, remove when failed or
  cancelled.
- **A click on a row opens a completed download's file.** It is the table's
  click action (`rowClicked`, sent on release, `clickedRow`), not
  `tableView(_:shouldSelectRow:)`, which now only refuses selection: that
  callback runs on the press, so a press that went on to drag would have
  opened the file too (it did, before TASK-418, on a single click although
  its comment said double-click). `DownloadRowClick.fileToOpen` is the rule:
  completed, with a destination, click count 1 (a double-click opens once).
  The test host showed `NSTableView` sends its click action with selection
  refused.[^task-418]
- **The file-type icon (TASK-418).** Each row starts with a 32 pt icon, like
  a document window's title-bar proxy icon, and dragging it hands the file
  itself to another app: a Finder folder, Mail, a page's file input. It is
  the only part of the row that drags.

  | Row | Icon | Drags |
  |---|---|---|
  | Completed, file on disk | Finder's icon of the file (`NSWorkspace.icon(forFile:)`) | The file, as a copy |
  | Completed, file gone (moved or deleted) | The type's icon from the name, dimmed | No |
  | Downloading, failed, cancelled | The type's icon from the name, dimmed | No (an in-flight download already has its partial file at its destination, so the state is checked before the disk) |
  | No destination (the CRX item, a download WebKit never named, a row saved with an empty path) | The type's icon, dimmed | No |
  | No extension, or one nobody declares (`UTType(filenameExtension:)` answers a dynamic type, not nil) | The generic document icon | As above |

  The rule is `DownloadProxyIcon.resolve(state:filename:destinationURL:fileExists:)`
  (pure). A non-draggable icon is at 45 % alpha, has no tooltip and passes
  its press up the responder chain to the table, as the labels do.
- **The drag** (`DownloadProxyIconView`, the `NSDraggingSource`): the icon
  tracks its own press; once the pointer has moved 3 pt it is a drag, and
  nothing after that clicks, so starting, completing or cancelling a drag
  never opens the file; a release before that is a click and opens the file
  like a click on the row. The pasteboard carries the file URL (an `NSURL`
  writer); the source offers `.copy` only, inside Detour (a page's file
  input) as well as outside, so a Finder drop copies, the original stays in
  `~/Downloads` and the row keeps opening and revealing it. The file is
  looked for again when the drag starts; if it is gone no session starts and
  the row's icon turns dimmed. A static reference keeps the icon alive until
  the session ends, since the popover is transient and its rows reload.
  The icon accepts the first mouse, so a drag starts in a window that is not
  key.
- **The disk is read per change of state**, not per progress tick: the cell
  sets the icon in `configure` (a reused cell must not show the last item's
  icon) and again when the item's state, name or destination change, never
  from the byte-count sinks. The popover owns a `DownloadProxyIconCache`,
  keyed by download and those three inputs, since every reload configures
  every row again; it lives as long as the popover, which is made per
  click, so reopening the popover looks at the disk again.
- **Injected file actions.** The popover takes `DownloadFileActions` (open,
  reveal, file exists, icon image; `.live` uses `NSWorkspace` and
  `FileManager`), so tests open nothing on the machine running them.
- **The animation** (TASK-324) tosses a 36 pt SF Symbol into the download
  button, which catches it with a spring: the space editor's toss
  ([space editor](../sidebar/space-editor.md), `Toss.swift`), a true
  parabola under gravity with a 40 pt hop and at least 0.5 s, so a short or
  level throw arcs. It shrinks to 0.45 and turns a little the way it goes.
- **Where it starts:** each window notes the last left or right click on a
  web view in its content area (a local event monitor that hit-tests the
  content container, so the find bar, the drag handle or a snapshot of a
  tab another window owns do not count; point and `systemUptime`).
  `DownloadFlightStart.point` takes that click when it is at most 5 s old
  (60 s for Download Linked File, whose click is the right click that opened
  the menu) and inside the content, else the middle of the page. A link that opens a new
  tab first therefore starts at the click in the opener. (A
  `BrowserWebView.mouseDown` override was tried and replaced by the monitor,
  which covers any view in the content area, a Peek's or a split pane's.)
- With the sidebar collapsed the destination is the fixed point `(20, 20)`
  and nothing catches it. With Reduce Motion nothing flies: the button
  brightens back in.
- Before TASK-324: a quadratic arc from the middle of the page, 0.6 s
  ease-in, shrinking and fading; the button did not react.[^task-324]

## The CRX path

A `.crx` response is not a file download. `handleCRXDownload(from:)` adds a
**manual** item (`addManualItem`, with the window's scope) so the fetch is
visible in the list, fetches
the bytes itself with `URLSession` and a Chrome user agent, removes the item
when the fetch ends, and hands the data to the extension installer unless the
user cancelled the item meanwhile. Its animation uses the puzzle-piece symbol.
See [installer and CRX](../extensions/installer-and-crx.md).

# Edge cases

- **A never-shown background tab downloads too** (TASK-205). A tab's own
  navigation delegate (the delegate of a web view no window has claimed yet)
  answers `shouldPerformDownload` with `.download`, applies
  `responseHandling(for:)`, and implements both `didBecome` callbacks and the
  context-menu one, under its space's scope and with no animation.[^task-205]
- **Old `completedAt` values are save times.** Before TASK-143 every save
  wrote the current time into `completedAt` for every completed item, so a row
  written by an older build holds the time of its last save, not of the
  completion. Those values are loaded and kept as they are; the real time is
  not recoverable.
- **A download still running at quit is lost from the list.** The flush writes
  only finished, failed and cancelled items, as every save does.
- **An ordinary cancel leaves the partial file.** The popover's cancel button
  (`cancelDownload`) does not remove what was written; only the Private close
  and quit paths do.[^task-156]
- **A normal download still running at quit** is not cancelled or asked
  about: it ends with the process, its partial file stays, and it is lost
  from the list (next item).
- **An extension closing a Private window** (`windows.remove`) cancels that
  window's downloads without the question.
- **A CRX fetch from a Private window that closes** is cancelled with the
  window: it counts as a download in progress in the question, and no install
  prompt follows.
- **Cookies are another matter.** The Private profile's data store outlives a
  Private window ([incognito](../architecture/incognito.md)); only the
  download list is per window.
- **Clicking a completed row opens the file**, on a single click, from the
  table's click action (see the popover section).
- **Stale destinations.** A persisted item keeps its path; reveal and open do
  not check that the file still exists. The icon does: a completed row whose
  file is gone is dimmed and does not drag (checked when the popover
  configures the row, and again when a drag starts).
- **An empty saved destination loads as none.** A download that ended before
  WebKit chose a destination is saved with `""` (the column is NOT NULL);
  until TASK-418 `DownloadItem(record:)` turned that into a file URL for the
  working directory, so a non-nil `destinationURL` did not prove there was a
  file.
- **The animation needs finite points**; it returns silently otherwise, and
  when the download button has zero width. It draws in a click-through
  overlay over the window's content view that removes itself on landing.
- The destination directory is always the user's Downloads folder; there is
  no "ask where to save" setting.

# Tests

`DownloadProxyIconTests` (TASK-418) covers the icon rule for every state, a
missing file, no destination, an empty saved path (through
`DownloadItem(record:)`), a non-file URL, known and unknown types; the copy
mask in both contexts; the drag threshold; the click rule; the cache (one
disk read per change, none across progress); the icon view's press (click,
a wobble below the threshold, a drag that never clicks, a file gone at drag
start, a non-draggable icon passing its press on); and the popover: rows'
icons, `shouldSelectRow` opening nothing, a click on a completed row
(driven through `NSTableView`'s own press tracking in a borderless window)
opening once and one on a row in flight opening nothing, the icon's click
and drag, and reveal. The real drag session is not started in tests.
`DownloadManagerTests` also checks the empty saved destination round trip.
The runtime checks are in the [TASK-418 harness](../../docs/harness/task418/README.md):
a probe compiled into a harness build reads the popover's rows (the
endpoint cannot address popovers); the real drags need the screen unlocked.
The real drags (HID-posted, 2026-12-12) delivered the file, by name, size
and `%PDF` bytes, to a throwaway AppKit receiver (which saw a copy-only
mask), to a Finder folder (a real copy, not an alias, the original still in
`~/Downloads`), and to a page's drop zone and `<input type=file>` in Detour.
After a drag out to another app the popover closed and an auto-hidden
sidebar collapsed at once, and stayed so with the pointer on the page and
after a click. Mail and TextEdit were not tried.

What the harness had to learn on the way:

- **Hit-test with the window server, not window bounds.** On macOS 26 the
  Dock's window spans the whole display at the Dock level and takes clicks
  only where the Dock is drawn; `screencaptureui` can leave a full-display
  window the same way. `NSWindow.windowNumber(at:belowWindowWithWindowNumber:)`
  answers what a click would reach (it needs a window-server connection:
  `_ = NSApplication.shared`, else it returns 0).
- **Finder drops into a temp folder under `/private/var/folders` wait on an
  administrator-password prompt**: the drop reports success to the source
  (`.copy`) and nothing lands until someone answers. Use a folder in the
  home directory. Close the Finder window before deleting its folder: it
  stays on screen named after the parent ("T"), and the next run's folder
  opens as a tab in it.
- **HID-posted moves do not produce the edge strip's enter**, so the
  sidebar's hover reveal cannot be driven that way (no reveal in 4 s of
  moves along the edge, Detour active). The harness reveals through
  `sidebarHoverZoneEntered(.edge)`, what the tracking area calls; the
  tracking areas are also `.activeInActiveApp`, so another app in front
  (Finder, after a Finder drop) delays the enter until Detour is activated.

`DownloadManagerTests` covers the manager's persistence rules: the completion
time (set once, unchanged by later saves, carried across a relaunch, nil for
failed and cancelled items), the debounce (nothing written until it fires, one
save for a burst), the termination flush (writes a pending change, writes
nothing when none is pending) and that an in-flight download is never written.
For Private windows it covers the three scope rules as pure functions; that a
Private download leaves no row (debounced save, explicit save, termination
flush, relaunch) while a normal one next to it is saved; per-window lists,
badges and "Clear"; and, against a real `TabStore` on an in-memory database,
that `removeIncognitoSpace` drops the window's downloads, leaves other
windows' alone, and cancels one still in flight (a manual item's fetch
included); and which downloads `cancelPrivateDownloads` cancels for one window
and at quit.
`DownloadWindowScopeTests` checks the production wiring: a Private window's
`downloadScope`, and that closing it drops its download from
`DownloadManager.shared`.

`PrivateDownloadClosePolicyTests` covers the rule as pure functions (which
downloads a closing window or a quit cancels, when to ask, the wording), and
`PrivateDownloadCloseWindowTests` the window's `windowShouldClose` with the
question injected: no question with nothing in flight, declining keeps the
window and the download, going ahead cancels this window's downloads only, a
normal window never asks.

`PrivateDownloadTransferTests` uses a real `WKDownload` against a loopback
server that sends a large attachment slowly: WebKit keeps the download
running after its web view is gone and a cancel leaves the partial file (the
measurement), and closing a Private window stops the transfer and removes the
file.
- `DownloadFlightStartTests`: a fresh click inside the content is the start;
  no click, a stale one, one from the future or one outside the content
  start in the middle. `TossPathTests` cover the shared toss.
- `WebKitDelegateReachabilityTests.testEveryNavigationDelegateTakesContextMenuDownloads`.
- `DownloadOpenedTabPolicyTests` (the pure close rule) and
  `DownloadOpenedTabTests` (a tab opened for a download closes, TASK-205).

Not covered by tests: `downloadDidFinish` and `didFailWithError` with a real
`WKDownload`, the one-line call in `applicationWillTerminate`, the quit
confirmation's cancel in `applicationShouldTerminate`, the alert itself, the
scope the CRX creation site passes, the popover's layout, a real drag session, the animation's views and most of
the download policy branches. Unpacking and verifying a CRX have
their own suites (see [testing extensions](../extensions/testing-extensions.md));
the interception in `handleCRXDownload` does not.

# Related

- [BrowserWindowController](../architecture/browser-window-controller.md) - owns the navigation delegate that decides the policy.
- [Session database](../architecture/session-database.md) - the `download` table.
- [Incognito](../architecture/incognito.md) - what else a Private window does not keep.
- [Installer and CRX](../extensions/installer-and-crx.md) - what happens to an intercepted `.crx`.
- [Sidebar overview](../sidebar/overview.md) - the bottom bar that holds the download button.
- [External apps](./external-apps.md) - the sibling branch of the same policy function, for non-web schemes.

[^task-156]: A Private window's download still running when the window closes is cancelled, after asking
[^task-205]: Routed and new-tab clicks that turn into downloads leave an empty tab
[^task-324]: TASK-324
[^task-418]: Downloads file-type proxy icons in the popover that drag the downloaded file into other apps
