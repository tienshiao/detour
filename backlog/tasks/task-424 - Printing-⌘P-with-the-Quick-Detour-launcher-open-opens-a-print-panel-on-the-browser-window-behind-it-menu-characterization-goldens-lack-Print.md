---
id: TASK-424
title: >-
  Printing: ⌘P with the Quick Detour launcher open opens a print panel on the
  browser window behind it; menu characterization goldens lack Print
status: In Progress
assignee: []
created_date: '2026-12-12T10:24:00Z'
updated_date: '2026-12-12T10:24:00Z'
labels:
  - printing
  - quick-detour
dependencies: []
priority: medium
type: bug
ordinal: 505000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Found by the full DetourTests run on v0.6.0 (Dec 12 2026, 5175 tests, 8 failed). The Quick Detour launcher panel answers every window-controller command with an empty method so none falls through to the main window (TASK-348); printPage: (TASK-416) had none, so ⌘P with the launcher up went on to the browser window behind it (QuickDetourLauncherTests.testEveryBrowserWindowCommandStopsAtTheLauncher). MainMenuCharacterizationTests' structure golden and enablement list predate File › Print…, so 6 of its tests failed. The 8th failure is TASK-413 (separate).
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [ ] #1 With the Quick Detour launcher in front, ⌘P and File › Print… do nothing: no print panel opens on any window
- [ ] #2 MainMenuCharacterizationTests covers File › Print…: its place in the menu and its enablement in a normal window, a Private window, a Quick Detour and a quarantine
- [ ] #3 QuickDetourLauncherTests and MainMenuCharacterizationTests pass
<!-- AC:END -->
