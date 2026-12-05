---
type: Component
title: Local files (file://)
description: "How Detour opens file:// pages: documents from other apps and typed URLs arm the tab, whole-disk read access for subresources (the user's choice, measured against loadFileURL's folder scope), a file page's own links, and every untrusted way in refused."
resource: ../../Detour/Browser/LocalFileNavigationPolicy.swift
tags: [local-files, security, webkit, navigation]
status: draft
generated: { by: claude-code/claude-opus-5-5, at: 2026-12-05T01:30:00Z }
sources:
  - id: task-421
    resource: backlog:TASK-421
    title: "Local files: open file:// URLs and HTML documents"
  - id: policy
    resource: ../../Detour/Browser/LocalFileNavigationPolicy.swift
    title: LocalFileNavigationPolicy.swift (LocalFile, LocalFileNavigationPolicy)
  - id: browser-tab
    resource: ../../Detour/Browser/BrowserTab.swift
    title: BrowserTab.swift (load(_:typed:allowingLocalFile:), armedLocalFileURL, authorizesNavigation)
  - id: app-delegate
    resource: ../../Detour/App/AppDelegate.swift
    title: AppDelegate.swift (application(_:open:), openExternalURLs, openLink)
  - id: tests
    resource: ../../DetourTests/LocalFileNavigationPolicyTests.swift
    title: LocalFileNavigationPolicyTests.swift
  - id: integration-tests
    resource: ../../DetourTests/LocalFileIntegrationTests.swift
    title: LocalFileIntegrationTests.swift
  - id: read-scope-spike
    resource: "Agent session notes, 2026-12-04: standalone WKWebView spike loading a file page three ways (not in the repository)"
    title: file:// read-scope spike
---

# Role

Detour opens local HTML files: a document opened from Finder, the Dock or
`open <path>` (Detour declares `public.html` and `public.xhtml` as a Viewer),
and a `file:///…` URL typed or pasted into the palette. Before TASK-421 both
did nothing: `application(_:open:)` skipped every URL but http/https, and
`AddressInputClassifier` read `file:///…` as a search.[^task-421]

A file page is a privileged document in the same sense as an
[internal page](./internal-pages.md): it can read the disk. So the same model
keeps everyone but the user from opening one.

# How it works

## Read access: the whole disk

`webView.load(URLRequest(url: fileURL))` in an unsandboxed app gets WebKit's
universal read access (a sandbox extension for `/`) for the web process.
`loadFileURL(_:allowingReadAccessTo:)` takes a narrower scope. Measured on
the page that prompted the task, whose images are absolute `file://` URLs in
an unrelated folder tree:[^read-scope-spike]

| Load | Page | Its images |
|---|---|---|
| `load(URLRequest)` | renders | load |
| `loadFileURL(…, allowingReadAccessTo: parent folder)` | renders | none load |
| `loadFileURL(…, allowingReadAccessTo: "/")` | renders | load |

The user chose the whole disk (2026-12-04), as Safari and Chrome give file
pages for subresources, so Detour keeps the plain `load(URLRequest)`. A file
page's *script* still cannot read other files: WebKit's file-origin rule
(`allowFileAccessFromFileURLs`, off) makes `fetch` and XHR of another file
fail, which `LocalFileIntegrationTests` checks.[^integration-tests]

## Who may open one: arming

As with internal pages, a `WKNavigationAction` does not say who asked for it,
so trust is carried out of band: a tab is **armed** for one file
(`armedLocalFileURL`).[^browser-tab]

| Entry point | Arms? | Callers |
|---|---|---|
| `BrowserTab.load(_:typed:allowingLocalFile: true)` | yes | the palette (window and Quick Detour, typed input only, not search or site-search URLs), the Quick Detour launcher, Open Documents through `openLink` (tab, Quick Detour, Quarantine, most recent space, new window), Cmd+click from a file page to another file, Opt-Cmd-click's Quick Detour copy of a file tab |
| `BrowserTab.loadRecordedURL(_:)` | yes, if the URL is a file | URLs Detour recorded: reload retry, rebuilding a closed tab, a favourite's or pinned entry's home |
| `wake()` / `loadIfStalled()` with the tab's own URL | yes | a slept or relaunched tab showing a file |
| `BrowserTab.load(_:)` | **never**; returns without loading | extensions' `tabs.create`, a page's `window.open`, Cmd+click on a web page |
| Extension `tabs.create`, `tabs.update`, `windows.create` | refused with "Cannot open a file:// URL" | `tabs.update` loads the web view directly, so it needs its own check |
| Automation `open_url` | refused (`invalid_arguments`) | it goes through the palette's own path, which would otherwise trust it |

`LocalFileNavigationPolicy.decision(...)` is pure and shared by both window
navigation delegates and the tab's own, through
`BrowserTab.authorizesNavigation(_:in:)`:[^policy]

| Condition | Decision |
|---|---|
| not a `file:` URL | `.notLocalFile` |
| the requesting frame's document is a file page (`securityOrigin.protocol == "file"`) | `.allowedFromLocalFile` (any frame) |
| a subframe | `.refused` |
| armed for the same file (compared by standardized path, so WebKit's re-encoding still matches) | `.allowedByArming`, spent |
| `.backForward` / `.reload` and the URL is a back/forward list entry | `.allowedAsRevisit` |
| anything else | `.refused` |

Why trusting a file page's own navigations is safe: an app load reports the
*current* document as its source frame, so a tab showing a file page would
vouch for any app load. Every app load of a file goes through
`BrowserTab.load`'s gate first, and the extension's direct `loadURL` refuses
the scheme, so a navigation that reaches the policy from a file page is that
page's link or script. A web page never gets that far: WebKit refuses a
non-file document's navigation to a file itself, and the policy refuses it
again.

## Where they go

Both window delegates decide file URLs first, before Cmd+click, Peek, Link
Routes and the external-app hand-off (`file` is not in
`ExternalAppLaunchPolicy.schemesLoadedInTheBrowser`). An allowed navigation
happens where WebKit puts it; in a browser window a Cmd+click from a file
page to another file opens a background tab through the trusted load. A
Quick Detour navigates in place instead.

A document from another app is placed like a link from that app by
`resolveExternalLinkRoute`: a file URL has no host, so only a From app route
or the Default decides. AppKit holds a document that launches
Detour until after `applicationDidFinishLaunching` (measured for launch URLs
under TASK-304, see [External links](./link-routing-external-links.md)), so
it is placed like a link while Detour runs; should one ever arrive earlier, it
waits in `linksAwaitingLaunch` for the session restore and gets a launching
link's fail-closed Quarantine rule. A Get URL Apple Event naming a
`file://` URL is still ignored; Open Documents is the one way in.

## Failures

A missing file shows the [error page](./error-pages.md), and Reload retries
it. The failure path never *switches* `lastAttemptedURL` to a file URL the
tab did not load itself (`isNameableFailingURL`), since Reload arms
`lastAttemptedURL`; a file page failing on a link to another file may name it.

# Gaps

- Shift-click (Peek) and Option-click (split) from a file page to another
  file navigate in place: those paths open tabs through untrusted loads.
- Forward into an error page re-attempts the original URL through plain
  `load(_:)`, which refuses a file; Reload works.
- A bare path typed without `file://` is still a search.

# Related

- [Internal pages (detour://)](./internal-pages.md) - the arming model this copies.
- [Error pages](./error-pages.md) - what a missing file shows.
- [External links](./link-routing-external-links.md) - how a document from another app is routed.
- [Opening tabs and windows](../extensions/opening-tabs-and-windows.md) - the extension APIs that refuse `file://`.

[^task-421]: TASK-421
[^read-scope-spike]: file:// read-scope spike
[^browser-tab]: BrowserTab.swift (load(_:typed:allowingLocalFile:), armedLocalFileURL, authorizesNavigation)
[^integration-tests]: LocalFileIntegrationTests.swift
[^policy]: LocalFileNavigationPolicy.swift (LocalFile, LocalFileNavigationPolicy)
