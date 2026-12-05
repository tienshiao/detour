---
id: TASK-423
title: >-
  Local files: Opt-Cmd-click and Open Link in Quick Detour open a file page's
  file links in a Quick Detour
status: In Progress
assignee:
  - '@claude'
created_date: '2026-12-05T03:23:00Z'
updated_date: '2026-12-05T03:23:00Z'
labels:
  - local-files
  - quick-detour
dependencies: []
priority: low
ordinal: 504000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
TASK-300's rule (QuickDetour.opensLinkInQuickDetour) sends only http/https links to a Quick Detour; anything else falls to a Cmd-click. It predates file support (TASK-421) and was meant to keep mailto: and similar links out. A Quick Detour already opens files (palette, documents, sidebar copy, Open in, archive restore), so a file page's link to a file should open there too, through the trusted load.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 opensLinkInQuickDetour accepts file URLs as well as http/https; mailto:, data:, detour: and other schemes still fall to a Cmd-click
- [ ] #2 On a file page, Opt-Cmd-click on a file link (setting on, real user gesture) opens a Quick Detour on the page's profile with the file; with the setting off it is a Cmd-click (background tab)
- [ ] #3 The link menu's Open Link in Quick Detour on a file page's file link opens a Quick Detour with the file; a file URL nobody vouched for opens nothing
- [ ] #4 Tests (pure rule + window-level trusted clicks + menu path); wiki updated
<!-- AC:END -->
