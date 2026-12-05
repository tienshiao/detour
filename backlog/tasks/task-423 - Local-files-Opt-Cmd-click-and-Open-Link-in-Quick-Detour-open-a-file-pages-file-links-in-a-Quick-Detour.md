---
id: TASK-423
title: >-
  Local files: Opt-Cmd-click and Open Link in Quick Detour open a file page's
  file links in a Quick Detour
status: Done
assignee:
  - '@claude'
created_date: '2026-12-05T03:23:00Z'
updated_date: '2026-12-05T03:47:00Z'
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
- [x] #1 opensLinkInQuickDetour accepts file URLs as well as http/https; mailto:, data:, detour: and other schemes still fall to a Cmd-click
- [x] #2 On a file page, Opt-Cmd-click on a file link (setting on, real user gesture) opens a Quick Detour on the page's profile with the file; with the setting off it is a Cmd-click (background tab)
- [x] #3 The link menu's Open Link in Quick Detour on a file page's file link opens a Quick Detour with the file; a file URL nobody vouched for opens nothing
- [x] #4 Tests (pure rule + window-level trusted clicks + menu path); wiki updated
<!-- AC:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
1. opensLinkInQuickDetour accepts file. 2. File branch: .quickDetour (user gesture) -> openQuickDetour(allowingLocalFile: true); otherwise Cmd. 3. openQuickDetour and openLinkInQuickDetourFromMenu thread allowingLocalFile; an unvouched file opens nothing. 4. Tests + wiki.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Why: the http/https rule (TASK-300) predates file support and only meant to keep mailto: and similar out. A Quick Detour already opened files by every other path (palette, documents, sidebar copy, Open in, archive restore via restoreArchivedPage).
Review (/code-review high, 51dd1c8e..0da1c4df): no bugs; three wording nits fixed in 3671f915 (InPageLinkClickBranch docs, the wiki arming table, test name).
Tests: new LocalFileLinkClickTests cases (Opt-Cmd opens a Quick Detour on the page's profile, setting off is a background tab, menu path opens only a vouched-for file) plus rule asserts in OpenInQuickDetourMenuTests and LinkRoutingEligibilityTests. 116 across LocalFileLinkClick/OpenInQuickDetourMenu/LinkRoutingEligibility/QuickDetourEntryPoints/LocalFileIntegration/QuickDetourWindow passed; InPageLinkRoutingTests passed in every run; 71 after the review fixes.
Pre-existing, not from this change: with InPageLinkRoutingTests + LocalFileIntegrationTests + LocalFileLinkClickTests + OpenInQuickDetourMenuTests + QuickDetourEntryPointsTests before it, QuickDetourWindowTests has 6 tests whose page never loads (10 s timeouts); identical on main's code (baseline run with this change reverted). In that order every later load stalls once Quick Detour windows have opened and closed; the new Quick Detour tests just bring the stall earlier. Each suite passes on its own. Screen was locked during these runs. Not investigated further; follow-up proposed to the user.
/verify (DETOUR_DATA_DIR=DetourVerify423, screen locked): Opt-Cmd-click on a typed file page's link opened a Quick Detour on Default showing second.html (window title 'Verify Second', no new tab); Cmd+W closed it; the link menu's Open Link in Quick Detour opened another with second.html. The Quick Detour's content did not paint in the screenshot (locked screen; the browser page reported visibilityState hidden too); the endpoint cannot script a Quick Detour page, so the loaded document is shown by its title only.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
On a file page, Opt-Cmd-click and the link menu's Open Link in Quick Detour now open a file link in a Quick Detour, as they do a web link; mailto:, data: and other schemes still fall to a background tab. Each goes through the trusted load the page's click vouches for; an unvouched file opens nothing. Found along the way: a pre-existing order-dependent stall in QuickDetourWindowTests (same on main), proposed as a follow-up.
<!-- SECTION:FINAL_SUMMARY:END -->
