---
id: TASK-422
title: >-
  Local files: Shift-, Option- and Opt-Cmd-click on a file page's link to
  another file act as on a web page
status: Done
assignee:
  - '@claude'
created_date: '2026-12-05T03:02:00Z'
updated_date: '2026-12-05T03:19:00Z'
labels:
  - local-files
  - navigation
dependencies: []
priority: low
ordinal: 503000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Follow-up to TASK-421. On a file:// page, Shift-click (Peek), Option-click (split) and Opt-Cmd-click on a link to another file navigate in place: the file branch of decidePolicy returns before the modifier branches, whose helpers (presentPeek/showPeekOverlay, openLinkInSplit) load through paths that refuse file URLs. Only Cmd-click was given the trusted load. Make the modifiers follow inPageLinkClickBranch for file links, through the trusted load. The refusal of untrusted loads (web pages, extensions, automation) stays.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 On a file page, a link to another file follows inPageLinkClickBranch: Shift-click opens it in a Peek, Option-click in a split pane, Cmd-click and Opt-Cmd-click in a background tab (Quick Detour takes web links only, TASK-300, as the link menu does)
- [x] #2 Inside a Peek, and with a Peek up, a file link navigates in place as a web link does there
- [x] #3 Only the Peek tab or split pane opened for the click is armed for that file; a web page's modifier click on a file link is still refused
- [x] #4 Integration tests in a window for each modifier plus the negative case; wiki gap removed
<!-- AC:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
1. decidePolicy file branch: after authorizesNavigation, for a link activation pick inPageLinkClickBranch(modifiers, target, QD setting): backgroundTab -> store.addTab(allowingLocalFile: true); peek -> presentPeek(..., allowingLocalFile: true) when peekHostTab resolves; split -> openLinkInSplit(..., allowingLocalFile: true) when no Peek is up; otherwise .allow in place.
2. presentPeek/showPeekOverlay gain allowingLocalFile; a fresh Peek tab loads a file through BrowserTab.load(_:allowingLocalFile:) so it is armed (web URLs keep peekWebView.load).
3. Window-level integration tests (LocalFileIntegrationTests): Shift/Option/Opt-Cmd/Cmd on a file page; a file link inside a Peek; a web page's Shift-click on a file link is refused.
4. Wiki local-files.md: modifiers row, gap removed; log line.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Opt-Cmd already opened a background tab before this task (the old Cmd branch matched .command, which Opt-Cmd contains); TASK-421's gap list and the explanation to the user were wrong about it. Only Shift (Peek) and Option (split) navigated in place.
Implementation: decidePolicy's file branch runs inPageLinkClickBranch for an allowed link click (openLocalFileLink): background tab / Peek (presentPeek -> showPeekOverlay(allowingLocalFile:), a file loads through the Peek tab's own BrowserTab.load, which arms it) / split (openLinkInSplit(allowingLocalFile:)); a Peek up keeps Shift/Option in place. restorePeekOverlayIfNeeded passes allowingLocalFile for a recorded file peekURL.
Review (/code-review high, 8cb48e60..59921453): showPeekOverlay refuses an unvouched file before any state change (a refused Peek used to record peekURL, which a re-present trusts); Option-in-Peek wording fixed (a web link downloads there). Fixed in e249b0e8.
Tests: LocalFileLinkClickTests (7, trusted AutomationInput clicks — WebKit gives a script MouseEvent no modifier flags); without the fix the Peek, split, inside-Peek and trusted-load tests fail. 270 across 15 suites (LocalFile*, Peek*, ClosedPeek, FavoritePeekPersistence, RecentTabSwitcherPeek, InPageLinkRouting, LinkRoutingEligibility, SplitOpening, SplitTab, WebKitDelegateReachability) passed before review; 83 across the file and Peek suites after. Full suite not run.
/verify (DETOUR_DATA_DIR=DetourVerify422, detour-mcp trusted clicks, screen locked): Shift-click on a typed file page opened second.html in a Peek; Option-click made a split with second.html; a localhost web page's Option-click as control. The first split right after launch showed a blank, visibilityState hidden left pane once; not reproduced in three more runs (file without Peek, web after Peek, file after Peek all visible and painted) — attributed to the locked screen. Not checked by hand: real-mouse clicks (only AutomationInput's).
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
On a file page, a link to another file now goes where the same modifier click sends a web link: Shift opens a Peek, Option a split pane, Cmd and Opt-Cmd a background tab (Quick Detour takes web links only). Each new web view gets the trusted load the page's click vouches for; a refused file Peek changes nothing. Web pages, extensions and automation still cannot open files. Tests drive real modifier clicks via AutomationInput.
<!-- SECTION:FINAL_SUMMARY:END -->
