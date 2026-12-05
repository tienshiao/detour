---
id: TASK-422
title: >-
  Local files: Shift-, Option- and Opt-Cmd-click on a file page's link to
  another file act as on a web page
status: In Progress
assignee:
  - '@claude'
created_date: '2026-12-05T03:02:00Z'
updated_date: '2026-12-05T03:02:00Z'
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
- [ ] #1 On a file page, a link to another file follows inPageLinkClickBranch: Shift-click opens it in a Peek, Option-click in a split pane, Cmd-click and Opt-Cmd-click in a background tab (Quick Detour takes web links only, TASK-300, as the link menu does)
- [ ] #2 Inside a Peek, and with a Peek up, a file link navigates in place as a web link does there
- [ ] #3 Only the Peek tab or split pane opened for the click is armed for that file; a web page's modifier click on a file link is still refused
- [ ] #4 Integration tests in a window for each modifier plus the negative case; wiki gap removed
<!-- AC:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
1. decidePolicy file branch: after authorizesNavigation, for a link activation pick inPageLinkClickBranch(modifiers, target, QD setting): backgroundTab -> store.addTab(allowingLocalFile: true); peek -> presentPeek(..., allowingLocalFile: true) when peekHostTab resolves; split -> openLinkInSplit(..., allowingLocalFile: true) when no Peek is up; otherwise .allow in place.
2. presentPeek/showPeekOverlay gain allowingLocalFile; a fresh Peek tab loads a file through BrowserTab.load(_:allowingLocalFile:) so it is armed (web URLs keep peekWebView.load).
3. Window-level integration tests (LocalFileIntegrationTests): Shift/Option/Opt-Cmd/Cmd on a file page; a file link inside a Peek; a web page's Shift-click on a file link is refused.
4. Wiki local-files.md: modifiers row, gap removed; log line.
<!-- SECTION:PLAN:END -->
