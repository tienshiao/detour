---
id: TASK-424
title: >-
  Printing: ⌘P with the Quick Detour launcher open opens a print panel on the
  browser window behind it; menu characterization goldens lack Print
status: Done
assignee: []
created_date: '2026-12-12T10:24:00Z'
updated_date: '2026-12-12T10:30:00Z'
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
- [x] #1 With the Quick Detour launcher in front, ⌘P and File › Print… do nothing: no print panel opens on any window
- [x] #2 MainMenuCharacterizationTests covers File › Print…: its place in the menu and its enablement in a normal window, a Private window, a Quick Detour and a quarantine
- [x] #3 QuickDetourLauncherTests and MainMenuCharacterizationTests pass
<!-- AC:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
2026-12-12: fix c7c185b1 (launcher printPage: stub; Print… in MainMenuCharacterizationTests' structure golden and detourItems), review fix bbe6b4d3 (/code-review medium --fix: the with-a-page enablement tests read wc.canPrintPage in the menu's turn, since the .invalid error page commits at an uncontrolled time).
Tests: MainMenuCharacterizationTests + QuickDetourLauncherTests + PagePrintRulesTests x3 iterations: 102/0. The full v0.6.0 run (5175 tests, 8 failed) had 7 of these; the 8th is TASK-413.
Runtime (isolated DetourVerify424 Debug build, fixture page loaded): control with the browser window key, File › Print… opened one print sheet (dismissed with AX Cancel, lpstat empty); with the launcher key (front pid and AXFocusedWindow checked first), File › Print… is disabled and choosing it opened no sheet on any window. Driven through AX menu clicks: keys posted at the HID tap from the shell did not reach the app (a plain 'p' never reached a focused page field), so the key equivalent itself was not pressed; the menu item sends the same printPage: through the same responder chain.
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
With the Quick Detour launcher in front, File › Print… (⌘P) is disabled and does nothing; in 0.6.0 it fell through to the browser window behind and opened a print panel there. MainMenuCharacterizationTests now covers Print… (its place in File and its enablement per window kind). Verified by the three suites x3 and at runtime through Accessibility menu clicks (control opens a sheet, launcher case opens none). Not verified: the ⌘P key itself at runtime (posted keys did not reach the app).
<!-- SECTION:FINAL_SUMMARY:END -->
