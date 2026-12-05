import Foundation
import WebKit

/// Local files (`file://` URLs, TASK-421).
///
/// A file page is loaded with WebKit's default read access for an unsandboxed
/// app — the whole disk — so its images, styles and scripts load wherever they
/// live, as in Safari and Chrome (the user's decision of 2026-12-04: a page
/// that points at absolute `file://` paths outside its own folder must render).
/// Script on the page still cannot read other files: WebKit's file-origin rule
/// (`allowFileAccessFromFileURLs`, off by default) keeps `fetch`/XHR out.
///
/// Who may open one is the policy below.
nonisolated enum LocalFile {
    static let scheme = "file"

    static func isFileURL(_ url: URL?) -> Bool {
        url?.scheme?.caseInsensitiveCompare(scheme) == .orderedSame
    }

    /// Whether two file URLs name the same file (any query or fragment), so
    /// an arming survives WebKit re-encoding the path it reports.
    static func isSameFile(_ lhs: URL, _ rhs: URL) -> Bool {
        isFileURL(lhs) && isFileURL(rhs) && lhs.standardizedFileURL.path == rhs.standardizedFileURL.path
    }
}

/// Decides whether a navigation to a `file://` URL may proceed. Pure, so both
/// navigation delegates (`BrowserWindowController`, `QuickDetourWindowController`)
/// and the tab's own share one tested rule.
///
/// The model is `InternalPageNavigationPolicy`'s: a navigation action does not
/// say who asked for it — an app-initiated `load(_:)` reports the *current
/// document* as its source frame — so Detour's own trust is carried out of band.
/// `BrowserTab.load(_:typed:allowingLocalFile:)` arms the tab for one file; only
/// the user's own requests pass it (typed input, a document opened from another
/// app, a URL Detour itself recorded). Plain `BrowserTab.load(_:)`, which an
/// extension's `tabs.create`, a web page's `window.open` and every other
/// untrusted caller share, refuses the scheme outright, and so does the
/// extension tab's own `loadURL`. With app loads gated there, a navigation
/// whose requesting document is itself a file page is that page's own — a
/// link or script in a file the user opened — and goes through, as in Safari
/// and Chrome. A web page can never send a tab to a file: WebKit refuses that
/// itself, and this refuses it again.
nonisolated enum LocalFileNavigationPolicy {
    enum Decision: Equatable {
        /// Not a file URL: not this policy's business.
        case notLocalFile
        case refused
        /// Let through by the tab's arming, which the caller must now spend.
        case allowedByArming
        /// Asked for by a file page: one of its links, frames or scripts.
        case allowedFromLocalFile
        /// A back/forward or reload of a session entry; any arming is untouched.
        case allowedAsRevisit

        var allows: Bool { self != .notLocalFile && self != .refused }
    }

    /// - Parameters:
    ///   - targetsMainFrame: `navigationAction.targetFrame?.isMainFrame == true`.
    ///   - armedURL: the file the navigating tab was armed for, if any.
    ///   - requesterIsLocalFile: the requesting frame's document is a file page
    ///     (its security origin's protocol is `file`).
    ///   - sessionEntryURLs: the URLs in the web view's back/forward list.
    static func decision(for url: URL?, targetsMainFrame: Bool, navigationType: WKNavigationType,
                         armedURL: URL?, requesterIsLocalFile: Bool, sessionEntryURLs: Set<URL>) -> Decision {
        guard let url, LocalFile.isFileURL(url) else { return .notLocalFile }
        if requesterIsLocalFile { return .allowedFromLocalFile }
        // Detour's own requests are for a tab's main frame; a web page's
        // frames get nothing.
        guard targetsMainFrame else { return .refused }
        if let armedURL, LocalFile.isSameFile(armedURL, url) { return .allowedByArming }
        // A session restore arrives as `.backForward` with its list in place,
        // a reload as `.reload`; the URL must *be* one of the entries, which
        // only an armed load or a file page's own navigation put there.
        guard navigationType == .backForward || navigationType == .reload else { return .refused }
        return sessionEntryURLs.contains(where: { LocalFile.isSameFile($0, url) }) ? .allowedAsRevisit : .refused
    }

    /// Whether the frame that asked for `action` shows a file page. No frame
    /// (a load the app started in a fresh web view) is no file page.
    @MainActor static func requesterIsLocalFile(_ action: WKNavigationAction) -> Bool {
        guard let frame = action.requestingFrame else { return false }
        return frame.securityOrigin.`protocol`.caseInsensitiveCompare(LocalFile.scheme) == .orderedSame
    }
}
