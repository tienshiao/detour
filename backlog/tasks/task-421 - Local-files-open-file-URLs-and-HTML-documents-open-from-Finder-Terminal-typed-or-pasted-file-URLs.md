---
id: TASK-421
title: >-
  Local files: open file:// URLs and HTML documents (open from Finder/Terminal,
  typed or pasted file:// URLs)
status: In Progress
assignee:
  - '@claude'
created_date: '2026-12-05T01:03:00Z'
updated_date: '2026-12-05T01:08:00Z'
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
- [ ] #1 Opening an .html/.xhtml file from Finder or `open <path>` opens it in Detour where Link Routes send an external link with that sender (the Default when no From app route matches), including when the open launches Detour
- [ ] #2 A typed or pasted file:///… URL in the command palette loads the file (palette row says Go to, not Search)
- [ ] #3 file:// loads are allowed only from: typed input, Open Documents, Detour's own recorded URLs (session restore, wake, reload, pinned entries, favourites, closed tabs), and navigation from a file:// page; a web page, extension API or automation call cannot open a local file — a pure rule with positive and negative tests
- [ ] #4 Subresources the page references (including absolute file:// URLs outside its folder, as in the reported page) load according to the chosen read scope
- [ ] #5 A missing or unreadable file shows the error page; a file:// tab survives relaunch, sleep/wake and reload; the address bar, favicon and history handle the hostless URL sensibly
- [ ] #6 Verified at runtime with /verify in an isolated DETOUR_DATA_DIR instance (document delivered to that instance, not the production app)
<!-- AC:END -->

## Implementation Notes

<!-- SECTION:NOTES:BEGIN -->
Decision (user, 2026-12-04): whole-disk read scope for file:// pages (what WebKit's load(URLRequest) grants an unsandboxed app); implement now in a worktree because TASK-417/419/420 sidebar work is uncommitted on main.
<!-- SECTION:NOTES:END -->
