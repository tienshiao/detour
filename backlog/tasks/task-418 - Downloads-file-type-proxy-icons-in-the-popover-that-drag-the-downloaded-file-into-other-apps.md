---
id: TASK-418
title: >-
  Downloads: file-type proxy icons in the popover that drag the downloaded file
  into other apps
status: To Do
assignee: []
created_date: '2026-11-22T15:41:00Z'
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
- [ ] #1 Every row shows an icon for its file type: from the file name while downloading or when the file is absent, the Finder icon of the file once completed, and a generic document icon when the type is unknown
- [ ] #2 Dragging the icon of a completed download delivers the file itself, with its name and contents: checked with a Finder folder, another app (Mail or TextEdit) and a file upload target on a page in Detour
- [ ] #3 A drop in Finder copies the file; the original stays in Downloads and the row still opens and reveals it
- [ ] #4 No drag starts for a download that is in progress, failed or cancelled, has no destination, or whose file no longer exists, and its icon does not look draggable
- [ ] #5 Starting, completing or cancelling a drag never opens the file; a plain click on the row still opens it, and the Cancel, Reveal and Remove button works as before
- [ ] #6 The drag completes when it leaves the popover for another app, and afterwards neither the popover nor an auto-hidden sidebar is left stuck open
- [ ] #7 It works the same in a Private window, whose downloads are still not saved and are still listed only in that window
- [ ] #8 The rules for which icon a row shows and whether it can be dragged have tests covering each download state, a missing file and an empty saved path
- [ ] #9 Checked in the running app with a real drag into another app, in light and dark appearance, or the reason it could not be is recorded; wiki/features/downloads.md is updated
<!-- AC:END -->
