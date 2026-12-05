---
id: TASK-421
title: >-
  Local files: open file:// URLs and HTML documents (open from Finder/Terminal,
  typed or pasted file:// URLs)
status: In Progress
assignee:
  - '@claude'
created_date: '2026-12-05T01:03:00Z'
updated_date: '2026-12-05T01:56:00Z'
labels:
  - browser
  - navigation
dependencies: []
priority: medium
type: bug
ordinal: 502000
---

## Description

<!-- SECTION:DESCRIPTION:BEGIN -->
Reported 2026-12-04: `open /path/to/index.html` (Detour is the default handler for .html, Info.plist declares public.html/public.xhtml as Viewer) opens no tab and no Quick Detour window, and a typed or pasted file:///… URL does nothing useful.

Where it fails today (read 2026-12-04):
- AppDelegate.application(_:open:) → openExternalURLs skips every URL that is not http/https (its comment: "a file URL is ignored, as before"), so Open Documents events are dropped silently.
- AddressInputClassifier.directURL reads file:///… as a search (the authority parses as "file:" with an empty port).
- ExternalAppLaunchPolicy.schemesLoadedInTheBrowser has no "file", so a file:// navigation reaching decidePolicyFor is handed to the external-app path (BrowserWindowController+Navigation, QuickDetourWindowController+WebKit).

Spike (standalone WKWebView, unsandboxed like Detour, the reported page): webView.load(URLRequest(fileURL)) renders it and its images, which live in an unrelated folder tree under absolute file:// URLs; loadFileURL(_:allowingReadAccessTo: parent folder) renders the page with none of its images; allowingReadAccessTo "/" matches load(URLRequest). So the read scope is a product decision (whole disk vs the file's folder).

Provenance matters: BrowserTab.load(url) is also reached by page-created tabs, extension tabs.create/update, the automation endpoint and routed clicks; none of those may open local files. Mirror the internal-page pattern (load(_:arming:) / loadRecordedURL). Bare paths typed without file:// are out of scope.
<!-- SECTION:DESCRIPTION:END -->

## Acceptance Criteria
<!-- AC:BEGIN -->
- [x] #1 A typed or pasted file:///… URL in the command palette loads the file (palette row says Go to, not Search)
- [x] #2 file:// loads are allowed only from: typed input, Open Documents, Detour's own recorded URLs (session restore, wake, reload, pinned entries, favourites, closed tabs), and navigation from a file:// page; a web page, extension API or automation call cannot open a local file — a pure rule with positive and negative tests
- [x] #3 Subresources the page references (including absolute file:// URLs outside its folder, as in the reported page) load according to the chosen read scope
- [x] #4 A missing or unreadable file shows the error page; a file:// tab survives relaunch, sleep/wake and reload; the address bar, favicon and history handle the hostless URL sensibly
- [x] #5 Verified at runtime with /verify in an isolated DETOUR_DATA_DIR instance (document delivered to that instance, not the production app)
- [x] #6 Opening an .html/.xhtml file from Finder or `open <path>` opens it in Detour where the Default sends an external link (routes match web pages only, so no route, not even a From app route, takes a file), including when the open launches Detour
<!-- AC:END -->

## Implementation Plan

<!-- SECTION:PLAN:BEGIN -->
1. Pure rule LocalFileNavigationPolicy (Browser/LocalFileNavigationPolicy.swift): a file:// navigation is allowed when the tab was armed for that file, when the requesting frame's document is itself a file:// page, or as a back/forward/reload revisit of a session entry; everything else refused. Unit tests (positive + negative).
2. BrowserTab: plain load(_:) refuses file URLs (as it does detour://); load(_:typed:allowingLocalFile:) arms; loadRecordedURL, wake and loadIfStalled arm recorded file URLs; authorizesNavigation applies the rule and spends the arming; a failure never switches lastAttemptedURL to a file URL a web page chose.
3. Both navigation delegates (window, Quick Detour) decide file URLs first, like internal pages (no routes, peek, external-app hand-off); Cmd+click file→file in a window opens a background tab through the trusted path.
4. Trusted entry points: palette submit (window + Quick Detour), Open Documents (application(_:open:), queued while launching like Get URL links) → openLink → tab/Quick Detour/Quarantine/most-recent-space/new window, each passing allowingLocalFile.
5. AddressInputClassifier: file:// input is a URL (Go to row).
6. Extensions: tabs.create / tabs.update / windows.create refuse file:// with an error (tests in real extension context, mirroring the detour:// refusals).
7. Integration tests with real WKWebViews against a temp-dir fixture: armed load renders incl. an image outside the folder, web page cannot navigate/embed a file, unarmed load refused, sleep/wake + restore, missing file → error page.
8. /verify in an isolated DETOUR_DATA_DIR instance: open a document into it, type a file:// URL, check address bar/history/favicon.
<!-- SECTION:PLAN:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Decision (user, 2026-12-04): whole-disk read scope for file:// pages (what WebKit's load(URLRequest) grants an unsandboxed app); implement now in a worktree because TASK-417/419/420 sidebar work is uncommitted on main.

Review (/code-review high, 6f206736..4169c488): fixed link menu (New Tab/Window/Split/Quick Detour) + no peek for file links, Duplicate, Quick Detour Open in, arming after wake, extension popup open-URL ignores files. Injected-script finding resolved: WebKit gives extensions no file:// access unless _hasAccessToFileURLs is set (WebExtensionContext::permissionState; <all_urls> matches file only with AllowFileScheme); Detour never sets it; QuickDetourExtensionTests now proves an <all_urls> content script runs on a loopback page and not on a file page. Routes match web pages only (isRoutableURL), so documents go to the Default (AC #6 reworded). Address bar names the file and drops the 'not secure' icon for file pages; history keeps http/https only (existing rule, unchanged). API Explorer: file:// refusal button.
Tests: 325 across 17 suites (LocalFile*, AddressInputClassifier, AutomationTools, InternalPageIntegration, NavigationFailureURL, ExternalLinkRouting, DataURLTab, InPageLinkRouting, LinkRoutingEligibility, PageOpenedWindow, QuickDetourWindow, SplitOpening, SplitTab, WebKitDelegateReachability, the extension refusal + content-script tests) passed after fixes; then 82 across URLHost/QuickDetourWindow/QuickDetourTitleBar/LocalFile*/InternalPageIntegration. Full suite not run.
/verify (DETOUR_DATA_DIR=DetourVerify421, endpoint): open -n --env … the user's ui-review/index.html launched the instance and opened it (its images' folder ~/Projects/pagetoaster/.claude/worktrees/task-20.47 no longer exists, so they could not load); fixture page typed into the palette loaded with an image from a sibling folder (naturalWidth 32); link to second.html navigated; open -a while running delivered a third file to the test instance (production untouched); relaunch restored all file tabs, restored tab's Back went to index with its image; link menu Open Link in New Tab opened the file in a background tab; address bar shows 'index.html' with no warning. Not verified: the Finder double-click path (same Open Documents event), Option/Shift-click (documented: navigate in place).
<!-- SECTION:NOTES:END -->

## Final Summary

<!-- SECTION:FINAL_SUMMARY:BEGIN -->
Detour now opens local files: Open Documents (Finder, Dock, open <path>) and file:// URLs typed or pasted in the palette. File pages get WebKit's whole-disk read access for subresources (user's choice); their script still cannot fetch other files. Only the user's own requests and Detour's recorded URLs arm a tab for a file (LocalFileNavigationPolicy, the internal-page model); plain BrowserTab.load, extension tabs/windows APIs and automation open_url refuse file:// and extensions get no file access from WebKit. Documents are placed by the Link Routes Default. Gaps: Shift/Option/Opt-Cmd-click on a file page's file links navigate in place; forward into a file's error page does nothing (Reload works); file visits are not in history; bare paths are still searches.
<!-- SECTION:FINAL_SUMMARY:END -->
