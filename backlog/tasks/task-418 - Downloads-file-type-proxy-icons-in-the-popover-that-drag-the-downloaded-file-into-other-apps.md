---
id: TASK-418
title: >-
  Downloads: file-type proxy icons in the popover that drag the downloaded file
  into other apps
status: Done
assignee:
  - '@claude'
created_date: '2026-11-22T15:41:00Z'
updated_date: '2026-12-12T09:36:00Z'
labels:
  - downloads
dependencies: []
references:
  - Detour/Browser/Downloads/DownloadCellView.swift
  - Detour/Browser/Downloads/DownloadPopoverViewController.swift
  - Detour/Browser/Downloads/DownloadManager.swift
  - Detour/Browser/Window/BrowserWindowController+TabSidebar.swift
documentation:
  - wiki/features/downloads.md
priority: medium
type: feature
ordinal: 499000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Requested by the user 2026-11-22: each download in the Downloads popover should have a proxy icon, ideally matching the file type, that can be dragged into other applications, the way the document proxy icon in many Mac apps' title bars can. Today getting a downloaded file into another app means Reveal in Finder and dragging from there.

Constraints found reading the code when filing (nothing was run):

- The row (`DownloadCellView`) has no icon, and nothing in the app is a drag source for files; existing drags carry Detour's own sidebar and settings payloads.
- A completed row opens its file on a single click, from `tableView(_:shouldSelectRow:)` (the "Double-click" comment there is wrong). That is a selection callback, so a press that starts a drag may open the file too.
- The popover is `.transient`, created per click and anchored in the sidebar. A drag into another app takes the pointer out of it and may activate that app. With auto-hide on, the sidebar is held only while the popover is shown (TASK-127), and tracking areas send nothing during a drag.
- A saved download keeps its path without checking it: the file may be moved or deleted. A row saved with no destination stores an empty path, which `DownloadItem(record:)` turns into a file URL for the working directory instead of nil, so a non-nil `destinationURL` does not prove there is a file to show or drag.
- A download in flight already has a destination URL pointing at the partial file. The manual CRX item never has one.

Default chosen when filing, not confirmed by the user: a drag never moves the original out of Downloads (a drop in Finder makes a copy), so the row's Open and Reveal keep working. Moving would need the row to follow the file.

Out of scope: dragging a download still in progress, dragging several at once, and the proxy icon's Command-click path menu.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 Every row shows an icon for its file type: from the file name while downloading or when the file is absent, the Finder icon of the file once completed, and a generic document icon when the type is unknown
- [x] #2 Dragging the icon of a completed download delivers the file itself, with its name and contents: checked with a Finder folder, another app (Mail or TextEdit) and a file upload target on a page in Detour
- [x] #3 A drop in Finder copies the file; the original stays in Downloads and the row still opens and reveals it
- [x] #4 No drag starts for a download that is in progress, failed or cancelled, has no destination, or whose file no longer exists, and its icon does not look draggable
- [x] #5 Starting, completing or cancelling a drag never opens the file; a plain click on the row still opens it, and the Cancel, Reveal and Remove button works as before
- [x] #6 The drag completes when it leaves the popover for another app, and afterwards neither the popover nor an auto-hidden sidebar is left stuck open
- [x] #7 It works the same in a Private window, whose downloads are still not saved and are still listed only in that window
- [x] #8 The rules for which icon a row shows and whether it can be dragged have tests covering each download state, a missing file and an empty saved path
- [x] #9 Checked in the running app with a real drag into another app, in light and dark appearance, or the reason it could not be is recorded; wiki/features/downloads.md is updated
<!-- AC:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
Decisions (lead, 2026-11-24): only the icon is the drag handle, the rest of the row keeps its click; the drag offers copy only (Finder copies, the original stays, the row keeps working; if a target moves or aliases instead, report it, do not widen the mask); not draggable when in progress, failed, cancelled, without a destination or with the file gone, and such an icon is dimmed but still shows a type icon from the name (or a generic document); DownloadItem(record:) loads an empty saved path as nil.

1. DownloadItem(record:): empty destinationURL string -> nil (round trip test: saveNow writes "" for nil).
2. Pure rule DownloadProxyIcon.resolve(state:filename:destinationURL:fileExists:) -> icon kind (Finder icon of the file / type icon from the name / generic document) + drag URL; state gates before the existence check (an in-flight item has a partial file). Unknown type = UTType dynamic or absent -> generic. Tests for every state, missing file, nil and empty destination, known and unknown type.
3. DownloadProxyIconView (NSView, NSDraggingSource): mouseDown/mouseDragged/mouseUp; a press that passes the drag threshold begins a session (NSURL pasteboard writer, .copy for both contexts) and never clicks; a release without a drag is a click (opens). Existence re-checked at drag start. Dimmed when not draggable. Injectable click/drag-start closures for tests.
4. DownloadCellView: icon at the leading edge, set synchronously in configure and on state/filename/destination changes only (never the progress sinks); images cached per item by the popover (resolved per configure-input key, not per tick).
5. DownloadPopoverViewController: opening moves from shouldSelectRow (now just false) to the table's click action (clickedRow, clickCount 1); open/reveal/fileExists injected so tests never reach NSWorkspace. Prove in the test host that NSTableView sends its action when selection is refused; otherwise open after super.mouseDown in an AutomationTableView subclass.
6. Tests: DownloadProxyIconTests (rule, icon view gestures and mask), popover click tests, DownloadManagerTests record fix. Run with DownloadManagerTests, PrivateDownload*, AutomationInputTests/AutomationWindowKindsTests table cases.
7. Runtime (/verify, isolated DETOUR_DATA_DIR, DETOUR_MCP=1): locked-screen checks (completed download from a loopback attachment, row state, icon assignment via an env-gated harness kept in docs/harness); real drags (Finder folder, receiver app, file input page) and light/dark screenshots prepared as a runbook in the scratch folder if the screen stays locked.
8. wiki/features/downloads.md (sources, popover section, edge cases), wiki-lint, wiki/log.md line.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Implementation (agent-418, 2026-11-24, branch task-418):
- DownloadProxyIcon (pure): icon kind + drag URL per state; state gates before the disk (an in-flight item has its partial file at its destination); unknown type = no extension or a dynamic UTType -> generic document. DownloadRowClick.fileToOpen: completed, destination, click count 1. DownloadFileActions (open/reveal/fileExists/image) injected into the popover; DownloadProxyIconCache: one resolve per (state, name, destination) per item for the popover's life.
- DownloadProxyIconView: the drag source; tracks its own press (3 pt threshold); a press that became a drag never clicks; NSURL pasteboard writer; .copy for both contexts; file re-checked at drag start (gone -> no session, row re-resolved, icon dims); dimmed (alpha 0.45, no tooltip) and passes its press to the table when not draggable; a static reference keeps it alive until the session ends (transient popover, reloads).
- DownloadCellView: 32 pt icon at the leading edge; set synchronously in configure and on state/filename/destination changes, never from the progress sinks.
- DownloadPopoverViewController: opening moved from shouldSelectRow (now just false) to the table's click action. Proven in the test host: NSTableView sends its action with selection refused (a borderless window, the table's own tracking loop).
- DownloadItem(record:): an empty saved path loads as nil (was the working directory).
- No change to BrowserWindowController or the sidebar visibility code.

Review and tests (2026-11-24, commit 42d4b0ed):
- /code-review medium --fix: 3 nits fixed (a drag whose file was gone handed its release to the table after the row reconfigured the icon; a press survived a reconfigure for another file; the drag-start file check ignored the injected fileExists) + 2 regression tests.
- Tests (sandbox off, screen locked): DownloadProxyIconTests 25/0, DownloadManagerTests 37/0 (2 new), DownloadWindowScopeTests 2/0, PrivateDownloadClosePolicyTests 10/0, PrivateDownloadCloseWindowTests 5/0, PrivateDownloadTransferTests 2/0 (timed out once under load in a combined run, passed alone and in the final run), AutomationWindowKindsTests 11/0, DownloadFlightStartTests 5/0. AutomationInputTests 22/23: testARightClickOnASidebarRowsLabelOrIconOpensTheRowsMenu fails alone too ('sidebar rows to settle', row animation; nothing in this change touches the sidebar) - re-run with the screen unlocked.
- Runtime, screen LOCKED (harness build with docs/harness/task418 probe, isolated DetourVerify418-*, DETOUR_MCP=1, loopback fixture): locked-checks.py 14/14 PASS - real downloads report.pdf and notes.zzqq draggable at alpha 1 with Finder icons, slow.zip in flight dimmed 0.45; seeded rows: empty saved path loads with destination nil and is dimmed, completed with file gone dimmed, completed with file present draggable, failed with partial file dimmed; a Private window (endpoint opt-in in the run's own defaults domain) lists only its own download (draggable) and the normal popover does not list it; rows' effectiveAppearance follows set_appearance dark.
- PENDING (needs the screen unlocked; runbook docs/harness/task418/README.md, drag-checks.py written but not yet run): real drags into DropReceiver, a Finder folder (copy vs move/alias), the page's drop zone and <input type=file>; AC #6 popover/auto-hidden sidebar after a drag out; light/dark captures of the popover; a plain click on a row opening the file in the running app; TextEdit/Mail by hand.

Follow-up (2026-11-24, commits fc1232d1, 5e560a73):
- Correction to the note above: the first 14/14 locked run used a harness build made before the review fixes and the drag-source retain. Re-run on fc1232d1 + probe: locked-checks.py 14/14 PASS again.
- New test testAPressOnARowsIconReachesTheIcon: the window's own hit test (AutomationInput.hitView, press current) at a row's icon returns the DownloadProxyIconView, not the table, for a draggable and a dimmed icon. DownloadProxyIconTests 26/0.
- AutomationInputTests.testARightClickOnASidebarRowsLabelOrIconOpensTheRowsMenu fails the same way at f88e3e92 (before this task), screen locked: pre-existing, not caused by this change.
- drag-checks.py dry run (TASK418_DRY_RUN=1, nothing posted, screen locked): press/release points hit-check for the receiver, the page's #drop and #f, and the auto-hide sequence; found and fixed: the first popover of a launch was not on screen at the icon's point (the script now waits and reopens once), and the receiver is now placed beside the window, not over it. The Finder step and the captures are not dry-run (they open Finder / need painting).
- Still: no real drag session has started anywhere (tests replace the session; runtime is locked). ACs #2, #3, #6 and the drag/appearance part of #9 are entirely pending the unlocked run (docs/harness/task418/README.md).

Unlocked runtime run (2026-12-12, rebased onto main c8ff7b35, harness d281719b; download suites 98/0 on the rebased tree; locked-checks.py 14/14 again):
- Real HID drags from the popover icon: DropReceiver got detour-task418-report.pdf (name, 193 bytes, %PDF-1.4) with source mask copy only; a Finder folder got a real copy (not an alias), original still in ~/Downloads; the fixture page's #drop zone and <input type=file> in Detour both got the file (name, size, %PDF). #2 except Mail/TextEdit, #3.
- #6: sidebar auto-hidden, revealed, popover open with the sidebar held; after a drag out to DropReceiver the popover closed and the sidebar collapsed at once (not held), unchanged 3 s later with the pointer on the page and after a click on the page. The reveal before the drag went through the probe (sidebarHoverZoneEntered(.edge)): HID-posted moves give no edge-strip enter (timeline: no reveal in 4 s of moves, Detour active).
- Light and dark captures of the popover: icons of draggable rows at full strength, in both.
- #5: the plain-click-opens and Reveal paths rest on DownloadProxyIconTests (the real NSTableView press tracking); not clicked in the running app (it would open Preview on the Mac).
- Harness fixes on the way (d281719b): window-server hit test (the Dock's window spans the display, a stuck screencaptureui did too and was quit with the user's OK); Finder destination in the home folder (a /private/var/folders target waited on an admin-password prompt the user saw); Finder window closed on cleanup.
- Open: #2's Mail/TextEdit target was not tried (a throwaway AppKit receiver stood in).

2026-12-12: marked Done at the user's request. #2 is ticked with the stand-in receiver app (an AppKit drop target taking file URLs, as Mail and TextEdit do) as the other-app evidence; Mail and TextEdit themselves were not tried.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Each Downloads popover row starts with a 32 pt file-type icon (from the name while downloading or when the file is absent, the Finder icon once completed, a generic document for an unknown type). Dragging the icon of a finished download whose file exists hands the file itself to the drop target (an NSURL writer, copy only), so a Finder drop copies and the original stays in ~/Downloads; other rows' icons are dimmed and start no drag. A plain click on the row still opens the file, and a press that becomes a drag never does. Private windows behave the same and list only their own downloads. An empty saved path now loads as no destination.

Verification: download suites 98/0 on the rebased tree (DownloadProxyIconTests covers every state, a missing file and an empty path); screen-locked runtime checks 14/14; real HID drags into an AppKit receiver, a Finder folder, a page's drop zone and <input type=file> all delivered the file; after a drag out neither the popover nor an auto-hidden sidebar stayed open; light and dark captures.

Not verified: Mail or TextEdit as the target (a stand-in app was used); a click on a row in the running app (covered by tests); the hover reveal itself from real pointer moves (the harness reveals through the probe).
<!-- SECTION:FINAL_SUMMARY:END -->
