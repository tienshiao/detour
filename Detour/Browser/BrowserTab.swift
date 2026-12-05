import AppKit
import WebKit
import Combine
import os.log

private let webProcessLog = Logger(subsystem: "com.detourbrowser.mac", category: "web-process")
private let navigationPolicyLog = Logger(subsystem: "com.detourbrowser.mac", category: "navigation-policy")

// Private C API to enable PiP support in WKWebView on macOS
@_silgen_name("WKPreferencesSetAllowsPictureInPictureMediaPlayback")
private func WKPreferencesSetAllowsPictureInPictureMediaPlayback(_ preferences: AnyObject, _ allowed: Bool)

/// Container for a tab's webView plus whatever WebKit docks next to it (the
/// Web Inspector attaches as a sibling of the webView at any time). When the
/// container is hosted as a split pane its content must clip to the card's
/// rounded corners — the clipping lives here, on didAddSubview, so views that
/// attach AFTER the pane chrome was applied are clipped too. The container's
/// own layer must not clip (masksToBounds kills the pane's shadow).
final class WebViewContainerView: NSView {
    /// Rounded-card clipping applied to every subview; 0 restores defaults.
    var contentCornerRadius: CGFloat = 0 {
        didSet {
            guard contentCornerRadius != oldValue else { return }
            subviews.forEach(applyContentClipping)
        }
    }

    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        applyContentClipping(subview)
    }

    /// The tab's own web view. The docked Web Inspector is a WKWebView too,
    /// and a sibling, so the container is told which subview is the page.
    weak var hostedWebView: NSView? {
        didSet {
            guard hostedWebView !== oldValue else { return }
            NotificationCenter.default.removeObserver(self, name: NSView.frameDidChangeNotification, object: nil)
            guard let hostedWebView else { return }
            hostedWebView.postsFrameChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(webViewFrameDidChange),
                                                   name: NSView.frameDidChangeNotification, object: hostedWebView)
            applyDevToolbarLayout()
            subviews.forEach(applyContentClipping)
        }
    }

    /// Dev mode's toolbar above the web view (TASK-186.2), made the first
    /// time the page needs it, then hidden and shown.
    private(set) var devToolbar: DevToolbarView?

    var isShowingDevToolbar: Bool {
        guard let devToolbar else { return false }
        return !devToolbar.isHidden
    }

    /// Runs after the toolbar is shown, hidden or moved, so the window can
    /// keep its find bar clear of it.
    var onDevToolbarLayoutChange: (() -> Void)?

    /// Shows the dev toolbar, reading `url`, above the web view, or hides it
    /// and gives the web view its space back. Only the web view's top edge
    /// moves (`DevToolbarLayout`), so a docked Web Inspector keeps its place.
    func updateDevToolbar(shown: Bool, url: URL?) {
        if shown {
            let toolbar = devToolbar ?? makeDevToolbar()
            toolbar.url = url
            guard toolbar.isHidden else { return }
            toolbar.isHidden = false
        } else {
            guard let devToolbar, !devToolbar.isHidden else { return }
            devToolbar.isHidden = true
        }
        applyDevToolbarLayout()
        subviews.forEach(applyContentClipping)
        onDevToolbarLayoutChange?()
    }

    private func makeDevToolbar() -> DevToolbarView {
        let toolbar = DevToolbarView()
        toolbar.isHidden = true
        // No autoresizing: the frame-change sink and `resizeSubviews` frame
        // it from the web view, and an autoresize after the sink has already
        // placed it would shift it a second time mid-resize.
        toolbar.translatesAutoresizingMaskIntoConstraints = true
        toolbar.autoresizingMask = []
        addSubview(toolbar)
        devToolbar = toolbar
        return toolbar
    }

    /// Frames the web view and the toolbar for the current state. Hidden, the
    /// web view's top goes back to the container's top; a container that
    /// never showed the toolbar is left alone.
    func applyDevToolbarLayout() {
        guard let devToolbar, let webView = hostedWebView else { return }
        let frames = DevToolbarLayout.frames(containerBounds: bounds, webViewFrame: webView.frame,
                                             showsToolbar: !devToolbar.isHidden)
        if webView.frame != frames.webView { webView.frame = frames.webView }
        if let toolbarFrame = frames.toolbar, devToolbar.frame != toolbarFrame { devToolbar.frame = toolbarFrame }
    }

    /// Autoresizing keeps the web view's margins, which holds the toolbar's
    /// gap through a resize, except from a zero-sized container (a container
    /// is made at zero size and framed when hosted). Re-applying the layout
    /// covers that.
    override func resizeSubviews(withOldSize oldSize: NSSize) {
        super.resizeSubviews(withOldSize: oldSize)
        if isShowingDevToolbar { applyDevToolbarLayout() }
    }

    /// WebKit re-frames the web view when the inspector docks, undocks or is
    /// resized. It keeps the web view's top, so only the toolbar follows: to
    /// the web view's x and width when the inspector is docked on a side.
    @objc private func webViewFrameDidChange() {
        guard let devToolbar, !devToolbar.isHidden, let webView = hostedWebView else { return }
        let frame = DevToolbarLayout.toolbarFrame(containerBounds: bounds, webViewFrame: webView.frame)
        guard devToolbar.frame != frame else { return }
        devToolbar.frame = frame
        onDevToolbarLayoutChange?()
    }

    private func applyContentClipping(_ view: NSView) {
        view.wantsLayer = true
        guard let layer = view.layer else { return }
        layer.cornerRadius = contentCornerRadius
        layer.cornerCurve = .continuous
        layer.masksToBounds = contentCornerRadius > 0
        layer.maskedCorners = maskedCorners(for: view)
    }

    /// While the toolbar shows, it rounds the pane's top corners and the web
    /// view its bottom ones, so the two read as one card with no notch
    /// between them. The mask is in the layer's own coordinates, which AppKit
    /// flips for a view flipped relative to the container (`WKWebView` is):
    /// there `MaxY` is the bottom. Decided from `isFlipped`, not the layer's
    /// `contentsAreFlipped()`, which depends on where the layer tree is at the
    /// moment: a re-hosted split pane read unflipped and rounded the page's
    /// top corners.
    private func maskedCorners(for view: NSView) -> CACornerMask {
        guard isShowingDevToolbar else { return DevToolbarLayout.allCorners }
        let top: Bool
        if view === devToolbar {
            top = true
        } else if view === hostedWebView {
            top = false
        } else {
            return DevToolbarLayout.allCorners
        }
        let flipped = view.isFlipped != isFlipped
        return top == flipped ? DevToolbarLayout.bottomCorners : DevToolbarLayout.topCorners
    }
}

class BrowserTab: NSObject {
    let id: UUID
    private(set) var webView: WKWebView? {
        didSet {
            // Every web view a tab holds is one Detour created, so it can never
            // be an extension's background page however it is navigated
            // (TASK-66). A class check would miss it: extension tabs adopt a
            // plain WKWebView (TabStore.addExtensionTab), not a BrowserWebView.
            // Property observers do not run during init, so the two inits that
            // take a web view register theirs explicitly.
            if let webView {
                ExtensionPageHostRegistry.register(webView)
                FaviconLinkBridge.register(webView, for: self)
                MediaSessionBridge.register(webView, for: self)
                WebGLContextLossBridge.register(webView, for: self)
            }
        }
    }

    /// Wraps `webView` so WebKit's docked Web Inspector (a sibling view)
    /// travels with the webView across detach/reattach.
    private(set) var webViewContainer: WebViewContainerView?

    func ensureWebViewContainer() {
        guard let webView else { return }
        if let container = webViewContainer {
            // Self-heal: a container that lost its webView would host as an
            // empty (white, unresponsive) pane — re-wrap the live webView.
            if webView.superview !== container {
                webView.translatesAutoresizingMaskIntoConstraints = true
                webView.autoresizingMask = [.width, .height]
                webView.frame = container.bounds
                container.addSubview(webView)
            }
            container.hostedWebView = webView
            // Lays the toolbar out again over a re-wrapped web view.
            container.applyDevToolbarLayout()
            return
        }
        let container = WebViewContainerView()
        container.translatesAutoresizingMaskIntoConstraints = true
        container.autoresizingMask = [.width, .height]
        webView.translatesAutoresizingMaskIntoConstraints = true
        webView.autoresizingMask = [.width, .height]
        webView.frame = container.bounds
        container.addSubview(webView)
        container.hostedWebView = webView
        webViewContainer = container
    }

    private static func unarchiveInteractionState(_ data: Data) -> Any? {
        guard let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: data) else { return nil }
        unarchiver.requiresSecureCoding = false
        return unarchiver.decodeObject(forKey: NSKeyedArchiveRootObjectKey)
    }

    @Published var title: String = "New Tab"
    @Published var url: URL?
    @Published var isLoading: Bool = false
    @Published var isSleeping: Bool = false
    @Published var isPlayingAudio: Bool = false {
        didSet {
            guard isPlayingAudio != oldValue else { return }
            updatePlaybackSession()
            noteAudibilityChange(wasAudible: oldValue && !isMuted)
        }
    }
    @Published var isMuted: Bool = false {
        didSet {
            guard isMuted != oldValue else { return }
            postNowPlayingChange()
            noteAudibilityChange(wasAudible: isPlayingAudio && !oldValue)
        }
    }
    /// Playing sound the user can hear. Page mute (`PageMediaControl`) keeps
    /// `_isPlayingAudio` true, where the old script mute turned it off, so the
    /// gates that spare a tab for its sound — stale-tab sleep, automatic
    /// picture in picture, the GPU recycler — read this rather than
    /// `isPlayingAudio`.
    var isAudible: Bool { isPlayingAudio && !isMuted }

    /// The page is capturing the camera or the microphone. Sleeping or
    /// recycling would cut the capture off, so a non-forced `sleep()` (and so
    /// every sleep sweep) and the GPU recycler spare it like audible sound. Overridable so tests can
    /// stand in for a capture WebKit will not start without a device.
    var isCapturingMedia: Bool {
        guard let webView else { return false }
        return webView.cameraCaptureState != .none || webView.microphoneCaptureState != .none
    }

    /// When the tab last stopped being audible: playback paused or ended,
    /// the tab was muted, or its web view went away (TASK-305). The archive
    /// sweep counts "Archive tabs after" from the later of this and
    /// `lastDeselectedAt`, so music left playing in a background tab is not
    /// closed the moment it stops. In memory; a save folds it into the saved
    /// `lastDeselectedAt` (`archiveClockStart(now:)`).
    var lastAudibleAt: Date?
    /// The clock `lastAudibleAt` is read from; tests inject one.
    var audibilityClock: () -> Date = { Date() }

    private func noteAudibilityChange(wasAudible: Bool) {
        if wasAudible && !isAudible { lastAudibleAt = audibilityClock() }
    }

    /// Sound the user can hear from this tab or from its Peek, which the
    /// archive sweep would close with it.
    var isAudibleIncludingPeek: Bool { isAudible || (peekTab?.isAudible ?? false) }

    /// When the archive countdown of a deselected tab started (TASK-305):
    /// the later of its deselection and the end of its (or its Peek's) last
    /// audible playback; `now` while it is audible. Nil while selected.
    func archiveClockStart(now: Date) -> Date? {
        guard let lastDeselectedAt else { return nil }
        if isAudibleIncludingPeek { return now }
        return [lastDeselectedAt, lastAudibleAt, peekTab?.lastAudibleAt].compactMap { $0 }.max()
    }

    // MARK: Now playing (TASK-192) — written only by BrowserTab+NowPlaying.swift
    // and `releaseWebView`.

    /// The current run of audible playback, for the now-playing bar.
    var playbackSession: MediaPlaybackSession?
    /// The main frame's Media Session, as `MediaSessionBridge` last reported it.
    var mediaSession: MediaSessionReport?
    /// Frames (by their script's token) with a video in picture in picture.
    var pictureInPictureFrames: Set<String> = []
    /// `enterPictureInPicture()` asked a video to enter PiP and no frame has
    /// reported it yet; cleared by the report, by the script finding no video,
    /// or after `pictureInPictureEntryTimeout`.
    var isAwaitingPictureInPicture = false
    var pictureInPictureEntryWorkItem: DispatchWorkItem?
    /// The bar paused this tab: it stays on the bar while quiet, so the user
    /// can resume it there.
    var isPausedFromBar = false
    /// The bar's pause suspended the page's media (`setAllMediaPlaybackSuspended`)
    /// rather than calling the page's Media Session handler. A suspended page
    /// cannot start media itself, so selecting the tab lifts it.
    var isMediaSuspendedFromBar = false
    /// The `startedAt` of the run the user dismissed from the bar.
    var nowPlayingDismissedSessionStart: Date?
    @Published var canGoBack: Bool = false
    @Published var canGoForward: Bool = false
    @Published var blockedCount: Int = 0
    /// The URLs behind `blockedCount`: WebKit reports a blocked load once per
    /// content rule list that acted on it, and the filter lists overlap, so a
    /// resource is counted once per page (TASK-69).
    private var blockedURLs: Set<URL> = []
    @Published var estimatedProgress: Double = 0
    /// A load is in flight in a web view no window is showing, and its
    /// `estimatedProgress` has not moved for `loadStallInterval`. WebKit drops a
    /// hidden page's web process to background priority about a second after the
    /// navigation commits, so on a busy machine a script-heavy page can sit
    /// part-loaded until the tab is shown (TASK-124). The load is still real —
    /// `isLoading` stays true — this only tells the sidebar to stop drawing a
    /// bar that is going nowhere.
    @Published private(set) var isLoadProgressStalled = false
    /// How long a hidden load's progress may sit still before it counts as stalled.
    static var loadStallInterval: TimeInterval = 2
    private var loadStallWorkItem: DispatchWorkItem?
    /// The progress the sidebar row draws: nothing once a hidden load has stalled.
    var sidebarProgress: Double { isLoadProgressStalled ? 0 : estimatedProgress }
    /// How long a requested load may stay unstarted, once WebKit has reported
    /// the web process unresponsive, before the process is replaced (TASK-176).
    static var unresponsiveLoadPatience: TimeInterval = 5
    private var loadRecovery = UnresponsiveLoadRecovery()
    private var loadRecoveryWorkItem: DispatchWorkItem?
    /// True only inside the call that terminates an unresponsive web process.
    /// WebKit reports the termination to the navigation delegate before that
    /// call returns; the delegate must neither reload (the tab issues the load
    /// itself) nor count it as a crash.
    private(set) var isTerminatingUnresponsiveProcess = false
    /// The web process of each script dialog this tab has up.
    private var scriptDialogProcesses: [pid_t] = []
    /// How many script dialogs each web process has up, across tabs: a window
    /// a page opened shares its opener's process, and a dialog in one blocks
    /// both.
    private static var scriptDialogCounts: [pid_t: Int] = [:]
    private static let killWebContentProcessSelector = NSSelectorFromString("_killWebContentProcessAndResetState")
    @Published var favicon: NSImage?
    private(set) var faviconURL: URL?
    /// The space this tab belongs to. `wake()` resolves it to pick the
    /// configuration a new web view is built from, the profile and history
    /// lookups below go through it, and the session save and history visits are
    /// recorded under it — so it must always name a live space of the tab's
    /// profile.
    ///
    /// A favourite's backing tab has no space of its own (favourites belong to a
    /// *profile* and show in every space that shares it): it keeps the space it
    /// was brought to life in until a section move rehomes it onto the space it
    /// was dropped in, or that space is deleted and `TabStore` moves it onto
    /// another of the profile's (TASK-58).
    var spaceID: UUID?
    var parentID: UUID?
    /// What a routed link changed to show this tab (TASK-205), until it shows
    /// a page: if its first navigation becomes a download the tab closes and
    /// the windows are put back (`DownloadOpenedTab`).
    var routedOpen: RoutedOpenRecord?
    /// The tab was restored or put to sleep: it stands for a page the user
    /// kept, even when a wake without a saved session leaves its web view's
    /// back-forward list empty, so a download never closes it (TASK-205).
    private(set) var standsForSavedPage = false
    /// The profile whose `WKWebExtensionContext`s were told this tab is open
    /// (`ExtensionTabLifecycle.didOpen`); nil means the tab is not registered
    /// with any context. Weak: a removed profile must not be kept alive by a
    /// tab, and an unregistered tab reads as nil either way. Held here rather
    /// than derived from `spaceID` because favourite and Peek tabs belong to a
    /// profile without living in any space's tab list.
    weak var extensionRegisteredProfile: Profile?
    /// The profile whose settings govern this tab's pages (its content blocker
    /// whitelist, TASK-69): its space's, or — for a peek or favourite tab that
    /// lives in no space's list — the one its extension registration named.
    var owningProfile: Profile? {
        spaceID.flatMap { TabStore.shared.space(withID: $0)?.profile } ?? quickDetourProfile ?? extensionRegisteredProfile
    }
    /// The profile of the Quick Detour window this tab is the page of
    /// (TASK-193.1), set by `TabStore.openQuickDetourTab`; nil for every other
    /// tab. A Quick Detour tab has no `spaceID`, so this is what names its
    /// profile for the user agent, a rebuilt web view, and the history scope.
    /// Weak: `TabStore.profiles` owns profiles, and deleting one closes its
    /// Quick Detours first.
    weak var quickDetourProfile: Profile?
    /// The quarantine this tab is the page of (TASK-194): its own throwaway
    /// website data store, which its web view uses instead of any profile's.
    /// Set with `quickDetourProfile` (the Private profile) by
    /// `TabStore.openQuickDetourTab(quarantine:)`; nil for every other tab.
    /// Held strongly: the session's store lives as long as a page uses it.
    var quarantine: QuarantineSession?
    /// Whether this tab is a quarantine's page.
    var isQuarantined: Bool { quarantine != nil }
    /// The history scope this tab's visits are filed under (`historyVisit.spaceID`):
    /// its space, or a Quick Detour's per-profile scope
    /// (`QuickDetour.historySpaceID(forProfileID:)`), or for a Peek its host's
    /// (TASK-306). Nil for a tab that records nothing because it belongs to no
    /// scope — a favourite's backing tab before it has a space, a Peek no
    /// longer on its host.
    var historySpaceID: UUID? {
        spaceID ?? quickDetourProfile.map { QuickDetour.historySpaceID(forProfileID: $0.id) }
            ?? peekHost?.historySpaceID
    }
    /// Combine sinks installed by `ExtensionTabLifecycle.didOpen` that forward
    /// url/title/loading changes to the registered profile's contexts; cleared by
    /// `didClose`. Lives on the tab so every registered tab — normal, pinned,
    /// favourite, peek — is covered regardless of which list (if any) holds it.
    var extensionPropertyObservers = Set<AnyCancellable>()
    /// Non-nil when this tab is a member of a split group (two adjacent tabs
    /// rendered side by side as one sidebar item). Members of a group are always
    /// contiguous in `space.tabs`, in visual order (left pane first) — TabStore
    /// enforces this in every mutation.
    var splitGroupID: UUID?
    /// Width fraction of the split's left pane. Stored on every member; readers
    /// take the first member's value.
    var splitFraction: Double?
    /// Set by `load(_:typed:)` when the next load was deliberately submitted by
    /// the user (command palette URL/suggestion), so its history visit records as
    /// typed. Consumed via `consumeNextVisitIsTyped()`.
    private var nextVisitIsTyped = false
    /// The URL this tab last got a `historyURL` row for — written now, or already
    /// there and skipped by the 30 s dedup. A single-page app finishes loading
    /// the new URL *before* it rewrites `document.title`, so the recorded title
    /// is the previous page's; the late title is written back onto this URL and
    /// no other, so a tab that has since moved on never renames the page it left
    /// (TASK-88). Set only by `TabStore.recordHistoryVisit`, together with
    /// `lastRecordedHistoryAt`.
    var lastRecordedHistoryURL: URL?
    /// When the visit `lastRecordedVisitID` names was recorded — the start of
    /// the window in which a late title may still correct it
    /// (`HistoryTitleUpdatePolicy.correctionWindow`). Outside it the page is no
    /// longer settling, it is just rewriting its own title, and the history
    /// stops following (TASK-88). The window belongs to the *visit*: a later
    /// recorder pass that the 30 s dedup skips leaves it where it is, so a
    /// reload ten minutes on cannot write today's title onto this morning's
    /// visit (TASK-91).
    var lastRecordedHistoryAt: Date?
    /// The space that recording was filed under. A tab moved to another space
    /// (TASK-63) is writing another profile's history, so it may not keep
    /// correcting the visit it left behind (TASK-91).
    var lastRecordedHistorySpaceID: UUID?
    /// The id of the `historyVisit` row the recorder last wrote for this tab
    /// (TASK-91). A late title corrects *that* visit and no other — the shared
    /// `historyURL` row is one per URL, so correcting by URL renamed every visit
    /// of it, another profile's included. Nil while the insert is still in
    /// flight, or when the visit was skipped by the dedup for a URL this tab had
    /// not recorded itself; a correction with no id is dropped, and the next
    /// title event (or the dedup branch's retry) writes it.
    var lastRecordedVisitID: Int64?
    /// The web view's back/forward entry that was current when the recorder last
    /// ran (TASK-91). Same-document navigations are recognized by item identity:
    /// `pushState` and a popstate traversal select a *different* item, while
    /// `replaceState` rewrites this same item's URL — so query-string churn
    /// never becomes a visit. Weak: the list owns its items, and an entry that
    /// has fallen out of it must not be kept alive here.
    weak var lastRecordedBackForwardItem: WKBackForwardListItem?
    /// Bumped by every pass of `TabStore.recordHistoryVisit` that decides
    /// something — a visit written, or one left standing by the dedup. The
    /// insert hands its id back asynchronously, and the generation is what says
    /// whether that id is still the one this tab is holding: record A, record B,
    /// record A again, and A's first insert must not install its id over the
    /// third recording's (TASK-91).
    var historyRecordingGeneration: Int = 0
    /// How many times a window has hosted this tab's web view since that web
    /// view was created — the "show budget" `TabStore.sleepStaleTabs` uses to
    /// sleep tabs that are shown constantly but never idle long enough to sleep
    /// on time alone (pinned entries' and favourites' backing tabs). Every
    /// hide -> show of a web view strands a few purged IOSurfaces in the GPU
    /// process's per-WebContent-process pool, and only the WebContent process
    /// going away frees them (TASK-104 — see `TabStore.sleepShowBudget`).
    ///
    /// Reset wherever a fresh web view is built (`wake()`, and the inits that
    /// construct one — where the property simply starts at 0); the other
    /// assignments to `webView` set it to nil, which leaves the count
    /// meaningless rather than wrong. Never persisted: a restored tab starts
    /// asleep with no web view to have shown.
    private(set) var showsSinceWake: Int = 0
    private var cachedInteractionState: Data?

    // MARK: - Peek State
    /// A live peek is enumerated right after its host, so pointing at it here is
    /// what reports it open (TASK-52, see `ExtensionTabLifecycle`).
    var peekTab: BrowserTab? {
        didSet {
            // A Peek records history under its host's scope for as long as it
            // is the host's Peek (TASK-306). Closing, replacing or expanding it
            // (the expanded tab takes over the same web view and records for
            // itself) ends that: the old object would otherwise keep seeing
            // the web view's loads and file them a second time.
            if let old = oldValue, old !== peekTab, old.peekHost === self {
                old.peekHost = nil
                old.historyObservers.removeAll()
            }
            peekTab?.peekHost = self
            peekTab.map(ExtensionTabLifecycle.didPlace)
        }
    }
    /// The tab this one is the Peek of, while it is (TASK-306). Weak: the host
    /// owns its Peek, not the other way round.
    weak var peekHost: BrowserTab?
    /// The history subscriptions of a tab TabStore does not subscribe to
    /// itself: a Peek's (`TabStore.recordHistory(ofPeek:)`, TASK-306). Held on
    /// the tab so they go with it; the sinks hold the tab weakly. Dropped by
    /// `teardown()` and when the tab stops being its host's Peek.
    var historyObservers = Set<AnyCancellable>()
    var peekURL: URL?
    var peekInteractionState: Data?
    var peekFaviconURL: URL?
    @Published var peekFavicon: NSImage?

    func savePeekStateForPersistence() {
        // Not a refused extension page the peek's web view is still on
        // provisionally (`currentPageURL`, TASK-381).
        peekURL = peekTab.flatMap { $0.webView == nil ? nil : $0.currentPageURL } ?? peekURL
        peekFaviconURL = peekTab?.faviconURL ?? peekFaviconURL
        if let data = peekTab?.currentInteractionStateData() {
            peekInteractionState = data
        }
    }

    var displayPeekFavicon: NSImage? {
        peekTab?.favicon ?? peekFavicon
    }

    /// The page this tab's Peek shows: its live or parked tab's URL, else the
    /// URL saved for it (a parked Peek that never loaded, or a restored one).
    var peekPageURL: URL? {
        peekTab?.url ?? peekURL
    }

    /// Whether selecting this tab brings a Peek back over it: a live one is
    /// presented again, a parked or session-restored one is rebuilt from
    /// `peekURL` (`restorePeekOverlayIfNeeded`).
    var hasPeek: Bool {
        peekTab?.webView != nil || peekURL != nil
    }

    func clearPeekState() {
        peekTab = nil
        peekURL = nil
        peekInteractionState = nil
        peekFaviconURL = nil
        peekFavicon = nil
    }

    func downloadPeekFavicon() {
        guard let url = peekFaviconURL else { return }
        FaviconLoader.shared.load(from: url) { [weak self] image in
            guard let self, let image else { return }
            self.peekFavicon = image
        }
    }

    /// Restores the persisted peek columns of a session record and starts the
    /// peek favicon download; the shared tail of every TabRecord → BrowserTab
    /// rebuild in `TabStore.restoreSession`.
    func applyPersistedPeekState(from record: TabRecord) {
        peekURL = record.peekURL.flatMap { URL(string: $0) }
        peekInteractionState = record.peekInteractionState
        peekFaviconURL = record.peekFaviconURL.flatMap { URL(string: $0) }
        downloadPeekFavicon()
    }

    // MARK: - Archiving

    var lastDeselectedAt: Date?

    /// The Control+Tab switcher's picture of this tab (TASK-108), taken when
    /// the tab was last left on screen, and when. In memory only: a tab not
    /// left since launch is not offered by the switcher. Survives sleep.
    var switcherPreview: NSImage?
    var switcherPreviewAt: Date?
    /// Bumped per capture so a slower, older snapshot never overwrites a newer one.
    var switcherPreviewRequest = 0

    private var faviconCancellables = Set<AnyCancellable>()
    /// The URL the tab is on or trying to reach: what `load(_:)` asked for, the
    /// web view's URL as the observer records it, or the URL a provisional
    /// failure names (TASK-170: a page-started navigation's target, a
    /// redirect's). The target of Reload, and what the error page names
    /// unless the failure was a refused extension page (TASK-372).
    private var lastAttemptedURL: URL?
    /// What the provisional navigation in flight is loading, as the web view
    /// names it when the navigation starts (WebKit has already set it to the
    /// target then, and sets it back before a failure is reported): the URL a
    /// failure names when its error does not (TASK-372). Nil when it is not a
    /// URL a failure may name.
    private var provisionalURL: URL?
    /// Set from `wake()` until the fresh web view reports its first real URL.
    /// While it is set the URL observer ignores the web view's nil URL so `url`
    /// survives the wake; it is deliberately *not* `lastAttemptedURL`, which
    /// drives the error page: a failure then would have counted as one the user
    /// asked for (TASK-45).
    private var awaitingFirstURL = false
    /// Set from `wake()` when the fresh web view is handed the tab's cached
    /// session state, until a navigation commits, a user `load()` replaces the
    /// session, or the web view is released. While it is set a provisional
    /// failure keeps the restored session — no error page, and the persisted
    /// title stays — because nothing was asked for: the load that fails is the
    /// restore itself, whether WebKit started it or `loadIfStalled()` kicked it
    /// (TASK-45). `awaitingFirstURL` cannot stand in for this: the kick reports
    /// its URL synchronously, and the URL observer then also records it as
    /// `lastAttemptedURL`.
    private(set) var restoringSession = false
    /// The page `title` is the real title of — reported by its document, or
    /// persisted with it — or nil while the title is a placeholder. While the
    /// tab only shows that same page again it keeps the title rather than fall
    /// back to the URL: a web content process that dies (a crash, a memory
    /// kill) takes the web view's title with it, and a woken or reloaded page
    /// commits before its document has one. The placeholder used to replace
    /// the title then, and a tab put to sleep kept it across every relaunch
    /// after (TASK-227).
    private var titledURL: URL?
    /// The internal page this tab may navigate to, set only by
    /// `loadInternalPage(_:)` and by `wake()` for a tab that was already showing
    /// one. `InternalPageNavigationPolicy` refuses every other navigation to the
    /// internal scheme, so nothing that merely hands the tab a URL — an
    /// extension, a link, another app — can open a privileged page.
    private(set) var armedInternalPage: InternalPage?
    /// The local file this tab may navigate to (TASK-421), set only by a load
    /// the user asked for (`load(_:typed:allowingLocalFile:)`, a recorded URL,
    /// `wake()`). `LocalFileNavigationPolicy` refuses every other navigation
    /// to a `file://` URL that no file page asked for.
    private(set) var armedLocalFileURL: URL?
    /// The origin host of the extension context whose `webViewConfiguration`
    /// built this tab's current web view: the one extension whose pages that
    /// web view can show. Nil for any other configuration (a space's, a Quick
    /// Detour's, a page's window) and while the tab has no web view. Set only
    /// where Detour builds the web view from a context's configuration
    /// (`wake`, `TabStore.addExtensionTab`), so it is what the tab, the
    /// extension or a restored record asked for, never what a page chose.
    ///
    /// WebKit refuses a main-frame `webkit-extension://` load unless the
    /// configuration's `_requiredWebExtensionBaseURL` is that extension's
    /// (TASK-352), but a refused URL used to stay in `url`, and `wake` builds
    /// a tab whose `url` is an extension page from that extension's
    /// configuration: a web page's `window.open` of a non-web-accessible page
    /// loaded it after one sleep and Reload, and a relaunch restored it the
    /// same way (TASK-381). So `url` only takes an extension page this host
    /// serves (`mayAdopt`).
    private(set) var servedExtensionOriginHost: String?
    private static let blankURL = URL(string: "about:blank")!
    /// Whether the web view shows no page at all: it never navigated, or it fell
    /// back to `about:blank` after a provisional failure with nothing committed.
    private var webViewShowsNothing: Bool {
        webView?.url == nil || webView?.url == Self.blankURL
    }
    private var processTerminationCount = 0
    private var lastProcessTerminationAt: Date?
    private var navigationPending = false
    /// The `faviconSiteKey` of the page the favicon belongs to: a navigation
    /// to another key clears the icon and guesses the new site's `/favicon.ico`.
    private var previousFaviconSite: String?
    private var faviconGeneration: Int = 0
    /// The generation whose page-declared icon (a `<link rel=icon>`) has
    /// landed. The optimistic `/favicon.ico` guess must not overwrite it when
    /// it finishes second — `FaviconLinkBridge` reports the link early enough
    /// that the two downloads race (TASK-112).
    private var declaredFaviconGeneration: Int?

    private static func makeWebView(configuration: WKWebViewConfiguration) -> BrowserWebView {
        configuration.preferences.setValue(true, forKey: "developerExtrasEnabled")
        WKPreferencesSetAllowsPictureInPictureMediaPlayback(configuration.preferences, true)
        if configuration.urlSchemeHandler(forURLScheme: ErrorPage.scheme) == nil {
            configuration.setURLSchemeHandler(ErrorSchemeHandler(), forURLScheme: ErrorPage.scheme)
        }
        if configuration.urlSchemeHandler(forURLScheme: InternalPage.scheme) == nil {
            configuration.setURLSchemeHandler(InternalPageSchemeHandler(), forURLScheme: InternalPage.scheme)
        }
        InternalPageBridge.install(on: configuration)
        FaviconLinkBridge.install(on: configuration)
        MediaSessionBridge.install(on: configuration)
        WebGLContextLossBridge.install(on: configuration)
        let webView = BrowserWebView(frame: .zero, configuration: configuration)
        webView.isInspectable = true
        return webView
    }

    init(id: UUID = UUID(), configuration: WKWebViewConfiguration = WKWebViewConfiguration()) {
        self.id = id
        self.webView = Self.makeWebView(configuration: configuration)
        super.init()
        if let webView {
            ExtensionPageHostRegistry.register(webView)
            FaviconLinkBridge.register(webView, for: self)
            MediaSessionBridge.register(webView, for: self)
            WebGLContextLossBridge.register(webView, for: self)
        }
        webView?.navigationDelegate = self
        applyUserAgent()
        setupObservers()
        NotificationCenter.default.addObserver(self, selector: #selector(userAgentDidChange(_:)), name: .init("UserAgentDidChange"), object: nil)
    }

    /// Creates a tab that adopts an existing, already-loaded WKWebView.
    ///
    /// - Parameter servedExtensionOriginHost: the origin host of the extension
    ///   context whose configuration built `webView`, when one did
    ///   (`TabStore.addExtensionTab`); nil for every other web view.
    init(id: UUID = UUID(), webView: WKWebView, servedExtensionOriginHost: String? = nil) {
        self.id = id
        self.webView = webView
        self.servedExtensionOriginHost = servedExtensionOriginHost
        super.init()
        ExtensionPageHostRegistry.register(webView)
        FaviconLinkBridge.register(webView, for: self)
        MediaSessionBridge.register(webView, for: self)
        WebGLContextLossBridge.register(webView, for: self)
        webView.navigationDelegate = self
        self.webView?.isInspectable = true
        // Seed published properties from the existing webView state
        if mayAdopt(webView.url) { self.url = webView.url }
        if let t = webView.title, !t.isEmpty {
            self.title = t
            self.titledURL = self.url
        }
        self.isLoading = webView.isLoading
        self.canGoBack = webView.canGoBack
        self.canGoForward = webView.canGoForward
        setupObservers()
        if !webView.isLoading {
            fetchFavicon()
        }
    }

    /// Creates a sleeping tab that retains metadata but has no WebView.
    init(id: UUID, title: String, url: URL?, faviconURL: URL?,
         cachedInteractionState: Data?, spaceID: UUID) {
        self.id = id
        self.webView = nil
        self.isSleeping = true
        self.standsForSavedPage = true
        self.cachedInteractionState = cachedInteractionState
        self.spaceID = spaceID
        super.init()
        self.title = title
        // An empty persisted title is no title: the URL placeholder may replace it.
        self.titledURL = title.isEmpty ? nil : url
        self.url = url
        if let page = url.flatMap(InternalPage.init(url:)) {
            // A restored internal page has no favicon URL to download, and its
            // icon must be there while the tab is still asleep (TASK-86).
            applyInternalPageIcon(page)
        } else if let faviconURL {
            self.faviconURL = faviconURL
            self.previousFaviconSite = faviconSiteKey(for: url)
            downloadFavicon(from: faviconURL, generation: self.faviconGeneration)
        }
        NotificationCenter.default.addObserver(self, selector: #selector(userAgentDidChange(_:)), name: .init("UserAgentDidChange"), object: nil)
    }

    convenience init(id: UUID, title: String, archivedInteractionState: Data?, fallbackURL: URL?, faviconURL: URL? = nil, configuration: WKWebViewConfiguration = WKWebViewConfiguration()) {
        self.init(id: id, configuration: configuration)
        restoreArchivedPage(title: title, interactionState: archivedInteractionState, fallbackURL: fallbackURL,
                            faviconURL: faviconURL)
    }

    /// Brings a closed page back into this tab's new web view: its title and
    /// favicon until the page reports its own, and its back/forward list, else
    /// its address. A reopened closed tab, and a Quick Detour restored from
    /// the archive (TASK-193.5), whose tab knows its profile only once built.
    func restoreArchivedPage(title: String, interactionState archivedInteractionState: Data?, fallbackURL: URL?,
                             faviconURL: URL?) {
        self.title = title
        titledURL = title.isEmpty ? nil : fallbackURL
        if let faviconURL {
            self.faviconURL = faviconURL
            self.previousFaviconSite = faviconSiteKey(for: fallbackURL)
            downloadFavicon(from: faviconURL, generation: self.faviconGeneration)
        }
        if mayAdopt(fallbackURL) { self.url = fallbackURL }
        if let archivedInteractionState,
           let state = Self.unarchiveInteractionState(archivedInteractionState) {
            webView?.interactionState = state
        } else if let fallbackURL, InternalPage(url: fallbackURL) != nil || LocalFile.isFileURL(fallbackURL) {
            // Rebuilding a tab that *was* showing an internal page (or a local
            // file, TASK-421) — Reopen
            // Closed Tab, Undo Delete Space, a dormant pinned entry or
            // favourite going live — arms it, exactly as `wake()` does. Plain
            // `load(_:)` would refuse the scheme and leave the tab blank with
            // no way back (TASK-86). The URL can only be internal because an
            // armed load put it there in the first place: nothing else ever
            // commits one.
            loadRecordedURL(fallbackURL)
        } else if let fallbackURL {
            load(fallbackURL)
        }
    }

    deinit {
        webView?.removeObserver(self, forKeyPath: "_isPlayingAudio")
        NotificationCenter.default.removeObserver(self, name: .init("UserAgentDidChange"), object: nil)
    }

    /// Sets the web view's user agent from the profile of the tab's space.
    /// `init` runs this before the tab has a space; `load(_:)` runs it again,
    /// and a tab that never calls `load` (a window a page opened) is given it
    /// by the store once placed.
    func applyUserAgent() {
        // A quarantine's page is one of many Safari users (TASK-194), whatever
        // the Private profile's setting says.
        if isQuarantined {
            webView?.customUserAgent = Quarantine.userAgent
            return
        }
        // Its space's profile, or a Quick Detour's (TASK-193.1), which has no space.
        if let profile = spaceID.flatMap({ TabStore.shared.space(withID: $0)?.profile }) ?? quickDetourProfile {
            webView?.customUserAgent = profile.resolvedUserAgent()
        } else {
            // Fallback for tabs not yet assigned to a space
            webView?.customUserAgent = UserAgentMode.detourUserAgent
        }
    }

    /// Override the UA for domains that require Chrome (e.g. Chrome Web Store).
    /// Restores the normal UA when navigating away.
    func applySpoofedUserAgent(for url: URL) {
        if let spoofed = UserAgentMode.spoofedUserAgent(for: url.host) {
            webView?.customUserAgent = spoofed
        } else {
            applyUserAgent()
        }
    }

    @objc private func userAgentDidChange(_ notification: Notification) {
        if let profileID = notification.userInfo?["profileID"] as? UUID {
            let profileIDOfTab = spaceID.flatMap { TabStore.shared.space(withID: $0)?.profileID }
                ?? quickDetourProfile?.id
            guard profileIDOfTab == profileID else { return }
        }
        applyUserAgent()
    }

    func enterPictureInPicture() {
        guard let webView else { return }
        pictureInPictureEntryWillStart()
        let js = """
        (function search(doc) {
            for (const video of doc.querySelectorAll('video')) {
                if (!video.paused && video.webkitSupportsPresentationMode
                    && video.webkitSupportsPresentationMode('picture-in-picture')) {
                    video.webkitSetPresentationMode('picture-in-picture');
                    return true;
                }
            }
            for (const iframe of doc.querySelectorAll('iframe')) {
                try { if (search(iframe.contentDocument)) return true; } catch(e) {}
            }
            return false;
        })(document)
        """
        webView.evaluateJavaScript(js) { [weak self] result, _ in
            self?.pictureInPictureEntryDidFinish(requested: (result as? Bool) == true)
        }
    }

    func exitPictureInPicture() {
        guard let webView else { return }
        let js = """
        (function search(doc) {
            for (const video of doc.querySelectorAll('video')) {
                if (video.webkitPresentationMode === 'picture-in-picture') {
                    video.webkitSetPresentationMode('inline');
                    return true;
                }
            }
            for (const iframe of doc.querySelectorAll('iframe')) {
                try { if (search(iframe.contentDocument)) return true; } catch(e) {}
            }
            return false;
        })(document)
        """
        webView.evaluateJavaScript(js)
    }

    /// Mutes or unmutes the tab. The whole page, every frame and Web Audio
    /// included, through `PageMediaControl` (TASK-192); a WebKit without that
    /// SPI falls back to setting `muted` on the media elements script can
    /// reach, which misses cross-origin iframes and Web Audio.
    func toggleMute() {
        setMuted(!isMuted)
    }

    func setMuted(_ muted: Bool) {
        guard let webView else { return }
        isMuted = muted
        if PageMediaControl(webView: webView).setPageAudioMuted(muted) { return }
        let js = """
        (function search(doc) {
            doc.querySelectorAll('video, audio').forEach(el => el.muted = \(muted));
            for (const iframe of doc.querySelectorAll('iframe')) {
                try { search(iframe.contentDocument); } catch(e) {}
            }
        })(document)
        """
        webView.evaluateJavaScript(js)
    }

    /// Nonisolated, as NSObject's is: KVO calls it on the thread that changed
    /// the property. The value is read here and the change applied on main.
    nonisolated override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        if keyPath == "_isPlayingAudio" {
            let source = object as? WKWebView
            let playing = change?[.newKey] as? Bool ?? false
            DispatchQueue.main.async { [weak self] in
                // A change queued before `releaseWebView` removed the observer
                // must not mark a sleeping (or re-woken) tab audible.
                guard let self, let source, self.webView === source else { return }
                self.isPlayingAudio = playing
            }
        } else {
            super.observeValue(forKeyPath: keyPath, of: object, change: change, context: context)
        }
    }

    private func setupObservers() {
        guard let webView else { return }

        webView.publisher(for: \.url)
            .sink { [weak self] url in
                guard let self else { return }
                if url != nil { self.awaitingFirstURL = false }
                // A file arming not spent by the page that committed is dropped.
                if let url, !LocalFile.isFileURL(url) { self.armedLocalFileURL = nil }
                if let url, !InternalPage.isInternal(url) {
                    self.armedInternalPage = nil
                } else if let page = url.flatMap(InternalPage.init(url:)) {
                    self.applyInternalPageIcon(page)
                }
                // A session restore that fails before committing leaves the web
                // view on about:blank; that is not a page this tab is showing,
                // and must not become its URL or its retry target (TASK-45).
                let blankAfterFailedRestore = self.restoringSession && url == Self.blankURL
                if let url, !self.navigationPending, url.scheme != ErrorPage.scheme, !blankAfterFailedRestore {
                    self.lastAttemptedURL = url
                }
                if url?.scheme == ErrorPage.scheme { return }
                // A freshly woken web view emits nil before it has loaded anything —
                // keep the restored/pending URL (TASK-45).
                if url == nil, self.awaitingFirstURL { return }
                // After cancellation, webView URL reverts to nil — keep showing the attempted URL.
                if url == nil, self.lastAttemptedURL != nil { return }
                if blankAfterFailedRestore { return }
                // An extension page WebKit will refuse in this web view stays
                // out of `url`, where a wake would build it into its
                // extension's configuration (TASK-381).
                guard self.mayAdopt(url) else { return }
                self.url = url
            }
            .store(in: &faviconCancellables)

        webView.publisher(for: \.title)
            .sink { [weak self] _ in self?.updateTitle() }
            .store(in: &faviconCancellables)

        webView.publisher(for: \.url)
            .sink { [weak self] _ in self?.updateTitle() }
            .store(in: &faviconCancellables)

        webView.publisher(for: \.isLoading)
            .sink { [weak self] loading in
                guard let self else { return }
                self.isLoading = loading
                // Finished, failed, stopped, or refused before it began (a
                // download, an external-app link): either way the process
                // answered. A process that died reads the same way.
                if !loading { self.applyLoadRecovery(.answered) }
                if !loading && self.navigationPending {
                    self.navigationPending = false
                    self.updateTitle()
                }
            }
            .store(in: &faviconCancellables)

        webView.publisher(for: \.canGoBack)
            .assign(to: &$canGoBack)

        webView.publisher(for: \.canGoForward)
            .assign(to: &$canGoForward)

        webView.publisher(for: \.estimatedProgress)
            .assign(to: &$estimatedProgress)

        // Any movement — a progress step, or the load starting or ending —
        // clears the stall and restarts the clock.
        $isLoading.combineLatest($estimatedProgress)
            .sink { [weak self] loading, _ in self?.restartLoadStallTimer(isLoading: loading) }
            .store(in: &faviconCancellables)

        webView.addObserver(self, forKeyPath: "_isPlayingAudio", options: [.new], context: nil)
        // Page mute lives on the web view: a woken tab's new one starts unmuted.
        if isMuted { PageMediaControl(webView: webView).setPageAudioMuted(true) }

        webView.publisher(for: \.url)
            .compactMap { url -> (siteKey: String, url: URL)? in
                guard let url, url.scheme != nil, let siteKey = faviconSiteKey(for: url) else { return nil }
                return (siteKey, url)
            }
            .removeDuplicates { $0.siteKey == $1.siteKey }
            .sink { [weak self] siteKey, url in
                guard let self, !self.navigationPending else { return }
                guard url.scheme != ErrorPage.scheme else { return }
                guard self.previousFaviconSite != siteKey else { return }
                if self.previousFaviconSite != nil {
                    self.favicon = nil
                    self.faviconURL = nil
                }
                self.guessFavicon(for: url, siteKey: siteKey)
            }
            .store(in: &faviconCancellables)

        $isLoading
            .removeDuplicates()
            .filter { !$0 }
            .dropFirst()
            .sink { [weak self] _ in self?.fetchFavicon() }
            .store(in: &faviconCancellables)
    }

    private func restartLoadStallTimer(isLoading: Bool) {
        loadStallWorkItem?.cancel()
        loadStallWorkItem = nil
        if isLoadProgressStalled { isLoadProgressStalled = false }
        guard isLoading else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isLoading else { return }
            // A web view on screen runs at foreground priority; keep watching
            // in case the tab goes to the background mid-load.
            guard self.webView?.window == nil else {
                self.restartLoadStallTimer(isLoading: true)
                return
            }
            self.isLoadProgressStalled = true
        }
        loadStallWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.loadStallInterval, execute: item)
    }

    private func fetchFavicon() {
        guard let webView, webView.url?.scheme != ErrorPage.scheme else { return }
        let generation = self.faviconGeneration
        let js = "document.querySelector(\"\(FaviconLinkBridge.iconLinkSelector)\")?.href"
        webView.evaluateJavaScript(js) { [weak self] result, _ in
            guard let self, self.faviconGeneration == generation else { return }
            if let urlString = result as? String,
               let url = URL(string: urlString),
               url != self.faviconURL {
                self.downloadFavicon(from: url, generation: generation)
            }
        }
    }

    /// Starts a new favicon generation for `siteKey` and guesses the page's
    /// `/favicon.ico`. The guess is built from the URL's components, never
    /// `url.host`: that loses an IPv6 literal's brackets, and a string rebuilt
    /// from it does not parse (TASK-198).
    private func guessFavicon(for url: URL, siteKey: String) {
        faviconGeneration += 1
        previousFaviconSite = siteKey
        if let optimisticURL = faviconFallbackURL(for: url) {
            downloadFavicon(from: optimisticURL, generation: faviconGeneration, optimistic: true)
        }
    }

    /// A `<link rel=icon>` the page's document reported through
    /// `FaviconLinkBridge` — while it is still loading, which for a hidden
    /// background tab can be until it is first shown (TASK-112). Ignored unless
    /// it comes from the page the tab is showing now: a report still in flight
    /// from the document being left must not land on the next page's row.
    /// Downloads under the current generation, so a navigation that changes
    /// host after this drops the result like any other stale download.
    func pageDidReportFaviconLink(_ url: URL, originHost: String) {
        guard let pageURL = webView?.url, securityOriginHost(originHost, isHostOf: pageURL),
              pageURL.scheme != ErrorPage.scheme, !InternalPage.isInternal(pageURL),
              url != faviconURL else { return }
        downloadFavicon(from: url, generation: faviconGeneration)
    }

    /// Gives the tab an internal page's SF Symbol instead of a favicon, and
    /// stops any download still in flight for the page it replaced from landing
    /// on top of it (TASK-86). Called wherever a `detour://` URL becomes the
    /// tab's: an armed load, and a URL that committed by itself (a reload, or
    /// back/forward from a page the user had navigated on to).
    private func applyInternalPageIcon(_ page: InternalPage) {
        // Every `replaceState` of the page's `?q=` reports a new URL.
        let siteKey = faviconSiteKey(for: page.url)
        guard previousFaviconSite != siteKey || favicon == nil else { return }
        faviconGeneration += 1
        faviconURL = nil
        previousFaviconSite = siteKey
        favicon = NSImage(systemSymbolName: page.symbolName, accessibilityDescription: page.title)
    }

    private func downloadFavicon(from url: URL, generation: Int, optimistic: Bool = false) {
        // Fetched with the app's own URL session, outside the page's store:
        // a quarantine's page fetches none (TASK-194).
        guard !isQuarantined else { return }
        FaviconLoader.shared.load(from: url) { [weak self] image in
            guard let self, self.faviconGeneration == generation, let image else { return }
            if optimistic {
                guard self.declaredFaviconGeneration != generation else { return }
            } else {
                self.declaredFaviconGeneration = generation
            }
            self.faviconURL = url
            self.favicon = image
        }
    }

    /// Used when closing a tab to immediately stop media and release the webview.
    func teardown() {
        peekTab?.teardown()
        peekTab = nil
        historyObservers.removeAll()
        // The close point for every kind of tab (TASK-50). Teardown is the last
        // moment the web view still exists, and it is what every off-list path
        // calls — deactivateFavorite, removeFavorite, the favourite half of a
        // profile swap (its space tabs sleep instead and are closed in
        // `updateSpace`), the peek close paths — none of which produce a
        // TabStore remove notification.
        // No-op (and idempotent) when the tab was never reported open.
        ExtensionTabLifecycle.didClose(self)
        if webView != nil { GPUSurfaceTelemetry.shared.note(.close, tab: self) }
        webView?.pauseAllMediaPlayback(completionHandler: nil)
        releaseWebView()
    }

    /// Tears down observers, removes the webView and its container from the
    /// view hierarchy, and nils out both references. Shared by `teardown()`
    /// and `sleep()`.
    private func releaseWebView() {
        guard let webView else { return }
        webView.removeObserver(self, forKeyPath: "_isPlayingAudio")
        // The KVO observer above is the only writer of `isPlayingAudio`, and it
        // dispatches async — so a forced release mid-playback would otherwise pin
        // the flag true on a tab with no web view (sticky sidebar indicator, and
        // `sleepStaleTabs` would never auto-sleep the tab again).
        isPlayingAudio = false
        // Sleeping or closing takes the tab off the now-playing bar at once,
        // without the grace a pause gets.
        resetNowPlayingState()
        // Scoped to the web view being released: a stale flag would make the
        // *next* web view's cancellation look like a wake (TASK-45).
        awaitingFirstURL = false
        restoringSession = false
        faviconCancellables.removeAll()
        restartLoadStallTimer(isLoading: false)
        applyLoadRecovery(.reset)
        while !scriptDialogProcesses.isEmpty { scriptDialogDidEnd() }
        webView.removeFromSuperview()
        webViewContainer?.removeFromSuperview()
        webViewContainer = nil
        self.webView = nil
        servedExtensionOriginHost = nil
        // Scoped to the web view being released, like `awaitingFirstURL`.
        provisionalURL = nil
        // A woken web view builds a back/forward cache of its own (TASK-408).
        backForwardCacheTrimmedForDeselection = nil
    }

    /// The `lastDeselectedAt` of the hidden stretch whose back/forward cache
    /// was last trimmed (TASK-408), so a tab is trimmed once per stretch: a
    /// new deselection starts a new one, and so does a new web view
    /// (`releaseWebView` clears it).
    var backForwardCacheTrimmedForDeselection: Date?

    /// Drops the frozen pages WebKit keeps for this tab's back/forward entries
    /// (the back/forward cache), keeping the entries themselves: Back and
    /// Forward still work, and a trimmed entry loads again instead of resuming
    /// frozen (TASK-408). False when there is no web view or WebKit lacks the
    /// private `_clearBackForwardCache`.
    @discardableResult
    func clearBackForwardCache() -> Bool {
        let selector = NSSelectorFromString("_clearBackForwardCache")
        guard let webView, webView.responds(to: selector) else { return false }
        typealias Clear = @convention(c) (AnyObject, Selector) -> Void
        unsafeBitCast(webView.method(for: selector), to: Clear.self)(webView, selector)
        return true
    }

    /// A window just hosted this tab's web view — the pane was attached, or an
    /// occluded window carrying it came back on screen (TASK-104). Only
    /// meaningful while `webView != nil`; the count is reset by the next wake.
    func noteShown() {
        showsSinceWake += 1
        GPUSurfaceTelemetry.shared.note(.show, tab: self)
        // A load that stalled while hidden is on screen again: draw its bar
        // without waiting for the next progress step, which may never come
        // (a hung request, a slow first byte) (TASK-124).
        if isLoadProgressStalled { restartLoadStallTimer(isLoading: isLoading) }
    }

    /// Whether this tab is showing a page from the `webkit-extension://<host>/`
    /// origin. A live web view has already moved on when `url` has not (the
    /// published property only follows it through a KVO publisher), so the web
    /// view is preferred while one is attached; `url` covers a sleeping tab, or
    /// one whose web view another window owns.
    func showsExtensionPage(ofOriginHost host: String) -> Bool {
        guard let page = currentPageURL else { return false }
        return isExtensionPage(page, ofOriginHost: host)
    }

    /// The page this tab is on: its web view's URL, which moves before the
    /// published `url` does, unless that is an extension page the web view
    /// cannot show (WebKit refuses it; the provisional URL lingers until the
    /// error page loads, and in a window a page opened, after); else `url`.
    /// What a rehome, a move or the options-page lookup may act on: a refused
    /// URL taken from the web view would be retargeted, sleeping, onto the
    /// extension's live origin and woken in its configuration (TASK-381).
    var currentPageURL: URL? {
        if let live = webView?.url, mayAdopt(live) { return live }
        return url
    }

    /// Whether `candidate` may become `url`: anything but an extension page,
    /// and an extension page only from the origin this tab's web view is
    /// built for (`servedExtensionOriginHost`), which is exactly the page
    /// WebKit lets that web view load in its main frame. Applies to every
    /// write of `url` while the tab has a web view; the sleeping writes
    /// (restore, `retarget`) carry URLs that already passed it (TASK-381).
    private func mayAdopt(_ candidate: URL?) -> Bool {
        guard let candidate, isExtensionPageURL(candidate) else { return true }
        guard let served = servedExtensionOriginHost, let host = candidate.host else { return false }
        return host.caseInsensitiveCompare(served) == .orderedSame
    }

    // MARK: - Sleep / Wake

    /// `force` sleeps the tab even while it is playing audio (pausing the media
    /// first). Used when the tab must release its webView regardless of playback,
    /// e.g. a profile swap rebinding the tab to a different data store.
    func sleep(force: Bool = false) {
        // A non-forced sleep spares audible sound and camera/microphone
        // capture: it would end a call the user is still on. Checked here, not
        // only by the sweep's candidates, so `parkPeek` spares a capturing
        // peek too.
        guard let webView, !isSleeping, force || !(isAudible || isCapturingMedia) else { return }
        // A muted tab still plays: stop it as a forced sleep does.
        if force || isPlayingAudio {
            webView.pauseAllMediaPlayback(completionHandler: nil)
        }

        parkPeek(force: force)

        if let state = webView.interactionState {
            cachedInteractionState = try? NSKeyedArchiver.archivedData(withRootObject: state, requiringSecureCoding: false)
        }

        GPUSurfaceTelemetry.shared.note(.sleep, tab: self)
        releaseWebView()

        isSleeping = true
        standsForSavedPage = true
        isLoading = false
        estimatedProgress = 0
        canGoBack = false
        canGoForward = false
    }

    /// Parks this tab's peek — saves its state, sleeps it, and closes it to the
    /// extension contexts (TASK-57).
    ///
    /// The state has to be captured *before* the sleep, or a later save restores
    /// the peek to its open-time URL.
    ///
    /// A parked peek's sleep is a close as far as the contexts are concerned: it
    /// is never woken as the same object — `showPeekOverlay` builds a *new*
    /// `BrowserTab` and tears the parked one down — so leaving it registered
    /// would be a phantom open tab with no web view. The host keeps its
    /// `peekTab` reference regardless: the badge reads it through
    /// `displayPeekFavicon`.
    ///
    /// The close is gated on the peek having actually released its web view: a
    /// non-forced sleep spares an audible peek, which is still a live, reachable
    /// page the contexts must keep.
    ///
    /// Idempotent, and callable on a host that has no web view of its own:
    /// `sleep` parks the peek only while releasing the host's web view, so a
    /// path that must not leave a peek live behind a sleeping host (a move
    /// across profiles, `TabStore.carry`) parks it directly.
    func parkPeek(force: Bool) {
        guard let peek = peekTab else { return }
        savePeekStateForPersistence()
        peek.sleep(force: force)
        if peek.webView == nil {
            ExtensionTabLifecycle.didClose(peek)
        }
    }

    /// Rehomes the tab onto `url`, discarding the page it is currently showing.
    ///
    /// Used when a tab's origin dies under it: a reloaded `WKWebExtensionContext`
    /// gets a fresh `webkit-extension://<UUID>/` base URL, so the open page's
    /// native bindings are gone and only a load from the new origin revives it.
    ///
    /// Unlike `sleep(force:)` this *discards* `cachedInteractionState` — restoring
    /// it would put the tab straight back on the dead URL — and unlike `load` it
    /// does not navigate the existing web view: that view was built from the old
    /// context's configuration and cannot load the new origin at all. The tab is
    /// left sleeping so the display path (`claimWebView` → `wakeIfNeeded` →
    /// `wake`) rebuilds it against the new origin's configuration, which is also
    /// what makes this correct for a tab whose web view is owned by another
    /// window (or by none).
    func retarget(to url: URL) {
        webView?.pauseAllMediaPlayback(completionHandler: nil)
        parkPeek(force: true)
        releaseWebView()
        cachedInteractionState = nil

        isSleeping = true
        isLoading = false
        estimatedProgress = 0
        canGoBack = false
        canGoForward = false
        navigationPending = false

        self.url = url
        lastAttemptedURL = url
        // The kept title names the page at its new address too.
        if titledURL != nil { titledURL = url }
        // Title and favicon are deliberately kept, unlike `load`: this is the
        // *same page* coming back from a new internal origin, not a navigation to
        // somewhere else, so replacing them would flash a raw
        // `webkit-extension://<uuid>/…` title and drop an icon that is still
        // right. Adopting the new host also keeps the host-change observer in
        // `setupObservers` from clearing them when the page loads — which matters,
        // because an extension page's icon lives at an extension URL and could
        // not be fetched again.
        previousFaviconSite = faviconSiteKey(for: url)
    }

    /// - Parameter supersededByLoad: the caller loads another URL right away,
    ///   so a plain load of the tab's own URL is skipped. Arming is single-use
    ///   (`authorizesNavigation`): were both loads armed, whichever policy
    ///   decision came first would spend it and the other be refused.
    func wake(supersededByLoad: Bool = false) {
        guard webView == nil else { return }

        let space = spaceID.flatMap { TabStore.shared.space(withID: $0) }
        let (configuration, servedHost) = wakeConfiguration(in: space)
        self.webView = Self.makeWebView(configuration: configuration)
        servedExtensionOriginHost = servedHost
        webView?.navigationDelegate = self
        // A fresh web view means a fresh WebContent process and a fresh slice of
        // the GPU process's IOSurface pool: the show budget starts over (TASK-104).
        showsSinceWake = 0
        GPUSurfaceTelemetry.shared.note(.wake, tab: self)

        // The URL observer installed below replaces `url` with the fresh web
        // view's nil URL on its very first emission, which would lose:
        //
        //  - an extension page on a pending origin — restored from the previous
        //    launch before its extension's context loaded (TASK-24) — which is
        //    left unloaded below because its origin is dead, and which
        //    `Profile.resolvePendingExtensionPages` finds again *by `url`*;
        //  - the URL of a tab that has never had a web view — one created
        //    sleeping, like an extension page from `TabStore.makeTab(loading:)`
        //    (TASK-28) — before the load below reads it.
        //
        // `awaitingFirstURL` makes the observer ignore that nil until the web
        // view reports a real URL. It replaces seeding `lastAttemptedURL` here,
        // which also told `didFailProvisionalNavigation` that the user asked for
        // this navigation — so a restored tab whose wake failed offline got an
        // error page over its just-restored session (TASK-45).
        awaitingFirstURL = true
        let awaitingExtensionContext = space?.profile?.isAwaitingExtensionContext(url) == true
        let restoredState = awaitingExtensionContext
            ? nil : cachedInteractionState.flatMap(Self.unarchiveInteractionState)
        // Decided before the observers below run `updateTitle()` on their first
        // emission: while a session is being restored the persisted title stays.
        restoringSession = restoredState != nil

        applyUserAgent()
        setupObservers()

        if awaitingExtensionContext {
            // Nothing to load until the context does.
        } else if let restoredState {
            // An internal page among the restored entries needs no arming:
            // the policy admits it as a revisit of a session entry.
            webView?.interactionState = restoredState
        } else if let url, !supersededByLoad {
            // `url` is only ever internal because an armed load committed it:
            // `load(_:)` refuses the scheme and the policy cancels the rest.
            armedInternalPage = InternalPage(url: url)
            // Likewise a file: only a load the user asked for, or a file
            // page's own navigation, ever committed one (TASK-421).
            armedLocalFileURL = LocalFile.isFileURL(url) ? url : nil
            webView?.load(URLRequest(url: url))
        }

        isSleeping = false
        cachedInteractionState = nil

        // Notify extension contexts that this tab is now available.
        // WKWebExtension needs didOpenTab to associate the *new* webView with
        // this tab for content script messaging, so a placed tab is re-reported
        // on every wake. The profile comes from the configuration the web view
        // was actually built from, which for an extension page is the context's,
        // not the space's (TASK-52).
        ExtensionTabLifecycle.didCreateWebView(for: self)
    }

    /// The configuration a fresh web view for this tab must be built from.
    ///
    /// A `webkit-extension://` page can only load in the configuration of the
    /// context that serves its origin. Every web view on the profile's
    /// controller has WebKit's handler for the scheme, but the handler refuses
    /// a main-frame load (`NSURLErrorResourceUnavailable`) unless the
    /// configuration's `_requiredWebExtensionBaseURL` is that extension's, and
    /// only the context's own `webViewConfiguration` sets it (TASK-352) — which
    /// is why `TabStore.addExtensionTab` takes the context's configuration in
    /// the first place. So an extension tab is woken from its owning context's
    /// configuration, resolved by *origin host* because
    /// WebKit gives every loaded context a fresh base URL.
    ///
    /// Falls back to the space's configuration when no loaded context claims the
    /// origin (the extension was disabled or uninstalled, or this is a page
    /// restored from the previous launch whose context has not loaded yet — see
    /// `Profile.pendingExtensionOrigins`): the tab still gets a web view rather
    /// than crashing the wake.
    ///
    /// Trusts `url`: it only names an extension page that a web view built
    /// from that extension's configuration showed, or that a restore, a
    /// record or a rehome carried over from such a page (`mayAdopt`,
    /// TASK-381). Also returns the origin host the configuration serves,
    /// for `servedExtensionOriginHost`.
    private func wakeConfiguration(in space: Space?) -> (WKWebViewConfiguration, servedOriginHost: String?) {
        if let url, let host = url.host,
           url.scheme?.caseInsensitiveCompare(ExtensionPageURL.scheme) == .orderedSame,
           let profile = space?.profile,
           let extensionID = profile.extensionID(forOriginScheme: ExtensionPageURL.scheme, host: host),
           let context = profile.extensionContext(for: extensionID),
           let extensionConfig = context.webViewConfiguration {
            return (extensionConfig, context.baseURL.host)
        }
        if let space { return (space.makeWebViewConfiguration(), nil) }
        // A Quick Detour's page belongs to a profile and no space (TASK-193.1);
        // a quarantine's keeps its own store (TASK-194).
        if let quickDetourProfile {
            let configuration = Space.makeWebViewConfiguration(for: quickDetourProfile, inSpace: false)
            if let quarantine { configuration.websiteDataStore = quarantine.dataStore }
            return (configuration, nil)
        }
        return (WKWebViewConfiguration(), nil)
    }

    /// Records a web content process termination and returns how many have hit
    /// this tab in quick succession. Terminations more than 30s apart count as
    /// fresh incidents (an occasional crash always earns an auto-reload); a
    /// rapid streak means the page itself kills its process, and the caller
    /// should stop reload-looping it.
    func noteProcessTermination() -> Int {
        let now = Date()
        if let last = lastProcessTerminationAt, now.timeIntervalSince(last) < 30 {
            processTerminationCount += 1
        } else {
            processTerminationCount = 1
        }
        lastProcessTerminationAt = now
        return processTerminationCount
    }

    /// Returns whether the pending navigation was user-typed, resetting the flag.
    func consumeNextVisitIsTyped() -> Bool {
        defer { nextVisitIsTyped = false }
        return nextVisitIsTyped
    }

    func currentInteractionStateData() -> Data? {
        if let webView, let state = webView.interactionState {
            return try? NSKeyedArchiver.archivedData(withRootObject: state, requiringSecureCoding: false)
        }
        return cachedInteractionState
    }

    /// Starts the tab's own URL in a woken web view that never began loading —
    /// `claimWebView`'s safety net for a restore that did not navigate, or a web
    /// content process that died while unparented. Unlike `load(_:)` this is not
    /// a navigation the user asked for: it leaves `lastAttemptedURL`,
    /// `navigationPending`, title and favicon alone, so a restored session whose
    /// kick fails offline is kept rather than replaced by an error page (TASK-45).
    func loadIfStalled() {
        guard let webView, webView.url == nil, !webView.isLoading, let url else { return }
        // The tab's own URL, which only a load the policy let through set.
        if LocalFile.isFileURL(url) { armedLocalFileURL = url }
        webView.load(URLRequest(url: url))
    }

    /// Applies `ExtensionPageNavigationPolicy` and `InternalPageNavigationPolicy`
    /// for this tab, for whichever navigation delegate the web view has.
    ///
    /// The extension rule: only the extension's own frames, or Detour, may send
    /// a tab its configuration serves to one of its pages; a web page it frames
    /// may not (TASK-382).
    ///
    /// Arming is single-use, spent by the
    /// navigation it lets through: left armed for as long as the page is
    /// showing, the tab would wave through a redirect back to the internal
    /// scheme from the first history entry the user clicked. (An arming whose
    /// load never reaches the policy is dropped by the URL observer once a web
    /// page commits.)
    func authorizesNavigation(_ action: WKNavigationAction, in webView: WKWebView) -> Bool {
        let requester = ExtensionPageNavigationPolicy.requester(of: action)
        guard ExtensionPageNavigationPolicy.allows(
            action.request.url, targetsMainFrame: action.targetFrame?.isMainFrame == true,
            servedOriginHost: servedExtensionOriginHost, requester: requester)
        else {
            navigationPolicyLog.notice(
                "Refused a frame of \(requester?.originProtocol ?? "nil", privacy: .public)://\(requester?.originHost ?? "", privacy: .private) sending the tab to its extension's page")
            return false
        }
        if LocalFile.isFileURL(action.request.url) {
            let decision = LocalFileNavigationPolicy.decision(
                for: action.request.url, targetsMainFrame: action.targetFrame?.isMainFrame == true,
                navigationType: action.navigationType, armedURL: armedLocalFileURL,
                requesterIsLocalFile: LocalFileNavigationPolicy.requesterIsLocalFile(action),
                sessionEntryURLs: InternalPageNavigationPolicy.sessionEntryURLs(of: webView))
            if decision == .allowedByArming { armedLocalFileURL = nil }
            if !decision.allows {
                navigationPolicyLog.notice("Refused a file:// navigation no file page or user request asked for")
            }
            return decision.allows
        }
        // Not an internal URL: nothing to decide, and no back-forward list to walk.
        guard InternalPage.isInternal(action.request.url) else { return true }
        let decision = InternalPageNavigationPolicy.decision(
            for: action.request.url, targetsMainFrame: action.targetFrame?.isMainFrame == true,
            navigationType: action.navigationType, armedPage: armedInternalPage,
            sessionEntryURLs: InternalPageNavigationPolicy.sessionEntryURLs(of: webView))
        if decision == .allowedByArming { armedInternalPage = nil }
        return decision.allows
    }

    /// Navigates to a page Detour serves itself. The only way in: `load(_:)`
    /// refuses the internal scheme, because its callers include web content and
    /// extensions.
    func loadInternalPage(_ page: InternalPage) {
        load(page.url, arming: page)
        // After the load, which clears the favicon of the page being left.
        applyInternalPageIcon(page)
    }

    /// `allowingLocalFile` is for a load the user asked for — typed input, a
    /// document another app opened — and arms a `file://` URL (TASK-421).
    /// Without it, as for every caller that only hands the tab a URL (an
    /// extension, a page's `window.open`, a Cmd+click on a web page), a file
    /// URL is refused, like the internal scheme.
    func load(_ url: URL, typed: Bool = false, allowingLocalFile: Bool = false) {
        load(url, typed: typed, arming: nil, allowingLocalFile: allowingLocalFile)
    }

    /// Returns the tab to a URL Detour itself recorded from a committed
    /// navigation — this tab's own `url`/`lastAttemptedURL`, or the stored URL
    /// of the favourite, pinned entry or closed tab it backs — keeping an
    /// internal page's `?q=` state. Never for a URL that came from anywhere
    /// else (a page, an extension, another app, an error page's query string):
    /// for an internal URL this arms the tab. (`lastAttemptedURL` can name a
    /// failed URL a page chose, TASK-170, but never an internal one.)
    func loadRecordedURL(_ url: URL) {
        load(url, arming: InternalPage(url: url), allowingLocalFile: true)
    }

    private func load(_ url: URL, typed: Bool = false, arming page: InternalPage?, allowingLocalFile: Bool = false) {
        guard page != nil || !InternalPage.isInternal(url) else { return }
        let isLocalFile = LocalFile.isFileURL(url)
        guard allowingLocalFile || !isLocalFile else {
            navigationPolicyLog.notice("Refused a file:// load the user did not ask for")
            return
        }
        nextVisitIsTyped = typed
        // A later load is not the routed link's (TASK-205): `openLink` records
        // it after its own load, and a load the user starts in a tab whose
        // routed navigation was stopped must not put windows back.
        routedOpen = nil
        if isSleeping { wake(supersededByLoad: true) }
        // Both armings after the wake: a restored session's URL reaches the
        // URL observer during `wake`, and that observer drops either one.
        armedLocalFileURL = isLocalFile ? url : nil
        armedInternalPage = page
        // The user (or a caller acting for them) asked for this page: it
        // replaces whatever session was being restored, and a failure now earns
        // the error page.
        restoringSession = false
        lastAttemptedURL = url
        // Not an extension page this web view cannot show (TASK-381): it
        // fails, and in `url` a wake would build it into its extension's
        // configuration. `lastAttemptedURL` names it only until the failure,
        // which hands Reload the page the tab was on (TASK-372).
        if mayAdopt(url) { self.url = url }
        resetBlockedCount()
        navigationPending = true
        applySpoofedUserAgent(for: url)
        let siteKey = faviconSiteKey(for: url)
        if siteKey != previousFaviconSite {
            favicon = nil
            faviconURL = nil
        }
        // Optimistic favicon fetch for programmatic navigations.
        if let siteKey, url.scheme != ErrorPage.scheme, page == nil, siteKey != previousFaviconSite {
            guessFavicon(for: url, siteKey: siteKey)
        }
        updateTitle()
        issue(.url(url))
    }

    func reload() {
        if isSleeping { wake() }
        // The user asked for this page again: a failure from here on earns the
        // error page even if the session restore never committed (TASK-45).
        restoringSession = false
        if webView?.url?.scheme == ErrorPage.scheme {
            // The error page's own query string is not a recorded URL: a web
            // page can navigate to an error URL naming any `failedURL`.
            if let lastAttemptedURL {
                loadRecordedURL(lastAttemptedURL)
            } else if let retryURL = webView?.url.flatMap({ ErrorPage.originalURL(from: $0) }) {
                load(retryURL)
            }
        } else if webViewShowsNothing, let retryURL = lastAttemptedURL ?? url {
            // `url` is the fallback for a restored tab whose wake never
            // committed a navigation — nothing was "attempted" then (TASK-45),
            // but the user asking to reload must still retry the page.
            loadRecordedURL(retryURL)
        } else {
            issue(.reload)
        }
    }

    // MARK: - Unresponsive web process (TASK-175, TASK-176)

    /// The user's Stop. Goes through the recovery rule like a load does: a
    /// web process that never reads the stop would leave the tab "loading",
    /// with a Stop button that does nothing, for good.
    func stopLoading() {
        // With nothing in flight there is nothing for the process to answer,
        // and no `isLoading` change would ever clear the request.
        if webView?.isLoading == true { applyLoadRecovery(.stopped) }
        webView?.stopLoading()
    }

    /// The page put up a script dialog (alert, confirm, prompt) or took it
    /// down. Its process answers nothing while one is up, and that is the user
    /// taking their time, not a hang.
    func scriptDialogDidBegin() {
        let process = webProcessIdentifier
        scriptDialogProcesses.append(process)
        Self.scriptDialogCounts[process, default: 0] += 1
        applyLoadRecovery(.waitingOnUser)
    }

    func scriptDialogDidEnd() {
        guard let process = scriptDialogProcesses.popLast() else { return }
        let remaining = (Self.scriptDialogCounts[process] ?? 1) - 1
        Self.scriptDialogCounts[process] = remaining > 0 ? remaining : nil
    }

    /// Whether this tab's web process is held by a script dialog — this tab's,
    /// or one of another tab in the same process.
    private var isWaitingOnUser: Bool {
        if !scriptDialogProcesses.isEmpty { return true }
        let process = webProcessIdentifier
        return process != 0 && Self.scriptDialogCounts[process] != nil
    }

    /// 0 when there is no web view, no process yet, or no SPI.
    var webProcessIdentifier: pid_t {
        let selector = NSSelectorFromString("_webProcessIdentifier")
        guard let webView, webView.responds(to: selector) else { return 0 }
        typealias Getter = @convention(c) (AnyObject, Selector) -> pid_t
        return unsafeBitCast(webView.method(for: selector), to: Getter.self)(webView, selector)
    }

    /// WebKit reported a provisional load starting — through whichever
    /// navigation delegate the web view has, like the callbacks below.
    func didStartProvisionalNavigation() {
        provisionalURL = webView?.url.flatMap { Self.isNameableFailingURL($0, after: lastAttemptedURL) ? $0 : nil }
        applyLoadRecovery(.answered)
    }

    /// WebKit asked what to do with a main-frame navigation — through
    /// whichever navigation delegate the web view has. Only a web process that
    /// is reading its messages asks, so whatever was requested of it has been
    /// read. A request that ends here starts no provisional load: one the
    /// policy refuses (an external-app link), a jump within the document, a
    /// load that continues in another web process. While an earlier load keeps
    /// `isLoading` true nothing else would mark it answered, and the next
    /// unresponsive report — a busy page is enough — would replay it in a new
    /// process.
    func didReceiveMainFrameNavigationPolicyRequest() {
        applyLoadRecovery(.answered)
    }

    func webProcessDidBecomeUnresponsive() {
        // The symptom an abandoned GPU process produces, and killing that
        // process unfreezes the page where it is (TASK-175).
        MainActor.assumeIsolated { GPUProcessOrphanReaper.shared.sweep() }
        applyLoadRecovery(.becameUnresponsive)
    }

    func webProcessDidBecomeResponsive() {
        applyLoadRecovery(.becameResponsive)
    }

    /// The web process went away by itself (a crash, a memory kill).
    func webProcessDidTerminate() {
        applyLoadRecovery(.reset)
    }

    /// Asks the web view for `load`, in a fresh web process when this one is
    /// already known not to be reading its messages.
    private func issue(_ load: UnresponsiveLoadRecovery.Load) {
        // No web view, nothing to wait on: a request remembered here would be
        // replayed into whichever web view the tab got next.
        guard webView != nil else { return }
        guard !applyLoadRecovery(.requested(load)) else { return }
        perform(load)
        // Nothing went in flight (a reload with nothing to reload): there is
        // nothing to answer, and no `isLoading` change to say so later.
        if webView?.isLoading != true { applyLoadRecovery(.answered) }
    }

    private func perform(_ load: UnresponsiveLoadRecovery.Load) {
        switch load {
        case .reload: webView?.reload()
        case .url(let url): webView?.load(URLRequest(url: url))
        }
    }

    /// Returns whether the event ended with its load issued in a fresh web
    /// process.
    @discardableResult
    private func applyLoadRecovery(_ event: UnresponsiveLoadRecovery.Event) -> Bool {
        var event = event
        if isWaitingOnUser {
            switch event {
            case .becameUnresponsive, .patienceElapsed:
                // Not answering because the user has not: no hang, no wait.
                event = .waitingOnUser
            case .requested, .stopped:
                // Whatever was reported before the dialog went up is stale.
                _ = loadRecovery.handle(.waitingOnUser)
            default:
                break
            }
        }
        switch loadRecovery.handle(event) {
        case .none:
            return false
        case .waitForPatience(let token):
            loadRecoveryWorkItem?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.applyLoadRecovery(.patienceElapsed(token: token))
            }
            loadRecoveryWorkItem = item
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.unresponsiveLoadPatience, execute: item)
            return false
        case .terminate(let load):
            // The kill turns the web view's `isLoading` false, which the
            // observer reads as the navigation being over. The URL issued next
            // is that same navigation, still pending: without this a redirect
            // on the way would become the retry target and the row's icon.
            let navigationWasPending = navigationPending
            terminateUnresponsiveProcess()
            if case .url = load { navigationPending = navigationWasPending }
            perform(load)
            return true
        }
    }

    private func terminateUnresponsiveProcess() {
        guard let webView, webView.responds(to: Self.killWebContentProcessSelector) else { return }
        webProcessLog.notice("Terminating an unresponsive web process to start the load it never read")
        isTerminatingUnresponsiveProcess = true
        webView.perform(Self.killWebContentProcessSelector)
        isTerminatingUnresponsiveProcess = false
    }

    func didCommitNavigation() {
        // A session restore that fails falls back to about:blank, and WebKit
        // commits that: it is not a page the tab is showing, so the restored
        // session, title and pending state stay (TASK-45, the URL observer's
        // `blankAfterFailedRestore`). A session restored *onto* about:blank
        // (`window.open('')`, `tabs.create({url: 'about:blank'})`) is the one
        // exception: its commit is the restore succeeding.
        if restoringSession, webView?.url == Self.blankURL, url != Self.blankURL { return }
        routedOpen = nil
        provisionalURL = nil
        navigationPending = false
        restoringSession = false
        resetBlockedCount()
        updateTitle()
    }

    /// Counts a load a content rule list blocked — once per resource, however
    /// many lists acted on it (TASK-69).
    func recordBlockedLoad(of url: URL) {
        guard blockedURLs.insert(url).inserted else { return }
        blockedCount += 1
    }

    private func resetBlockedCount() {
        blockedURLs.removeAll()
        blockedCount = 0
    }

    /// WebKit reported a failure before anything committed — through whichever
    /// navigation delegate the web view had (the owning window's, or the tab's
    /// own while unclaimed).
    ///
    /// The failure of a navigation that *did* commit has no counterpart, and
    /// neither delegate implements `webView(_:didFail:withError:)`: there is a
    /// document on screen, WebKit finishes it with what arrived, and an error
    /// page would replace something the user is looking at. A YouTube Short
    /// whose HTML response stalled was playing when its main resource timed
    /// out a minute after commit, and became "The request timed out."
    /// (TASK-178).
    func didFailProvisionalNavigation(error: Error) {
        // A superseded load is followed by its replacement; nothing to show.
        guard !error.isIgnoredNavigationError else { return }
        // The restore of a cached session dying before it commits is not a
        // failed request of the user's: keep the session, title and favicon
        // (TASK-45). `reload()` goes through `load(_:)`, so retrying it still
        // shows the error page on failure.
        guard !restoringSession else { return }
        // The error page names, the tab shows and Reload retries the URL that
        // failed, which only the error knows for certain (TASK-170):
        // - a navigation the page started reached the tab only through the URL
        //   observer, and WebKit sets the web view's URL back to the committed
        //   page before it reports the failure, so `lastAttemptedURL` is that
        //   page by now;
        // - a load that redirected failed at the redirect's target, which the
        //   error names, as Chrome and Safari do (the user's decision);
        // - a window a page opened never had a URL of its own (TASK-167).
        // Never an internal URL: Reload hands `lastAttemptedURL` to
        // `loadRecordedURL`, which arms it, and a failing internal URL the tab
        // did not load itself is one a page chose. An armed load that fails
        // already set `lastAttemptedURL` to it.
        // An error that names no URL (WebKit's extension scheme handler
        // refusing a main frame) is about the navigation that started last
        // (TASK-372).
        let failingURL = (error as NSError).userInfo[NSURLErrorFailingURLErrorKey] as? URL ?? provisionalURL
        provisionalURL = nil
        var failedURL = lastAttemptedURL
        if let failingURL, Self.isNameableFailingURL(failingURL, after: lastAttemptedURL) { failedURL = failingURL }
        guard let failedURL else { return }
        // A refused extension page is named but not retried (the user's
        // decision, TASK-372): it never becomes `url` (TASK-381), and Reload
        // acts on the page the tab was on. A tab with no page of its own (a
        // window a page opened) has nothing else, and `reload()` falls back to
        // the error page's URL, which is refused again.
        lastAttemptedURL = mayAdopt(failedURL) ? failedURL : url
        showErrorPage(for: failedURL, error: error)
    }

    /// Whether a URL a failure reports may be named by the error page.
    /// Never a file the tab did not load itself either (TASK-421): Reload
    /// would arm it. A file page's own navigation to another file may be named,
    /// since that page could load it anyway (`LocalFileNavigationPolicy`).
    private static func isNameableFailingURL(_ url: URL, after lastAttemptedURL: URL?) -> Bool {
        url != blankURL && url.scheme != ErrorPage.scheme && !InternalPage.isInternal(url)
            && (!LocalFile.isFileURL(url) || LocalFile.isFileURL(lastAttemptedURL))
    }

    private func showErrorPage(for failedURL: URL, error: Error) {
        // A refused extension page is named by the error page but never
        // becomes `url` (TASK-381): the tab keeps the page it was on, or none.
        if mayAdopt(failedURL) { url = failedURL }
        favicon = nil
        faviconURL = nil
        faviconGeneration += 1
        previousFaviconSite = nil
        webView?.load(URLRequest(url: ErrorPage.url(for: failedURL, error: error)))
    }

    private func updateTitle() {
        // An internal page is named before it loads (TASK-86): without this the
        // sidebar would show the raw `detour://history/` for as long as the
        // navigation is pending, and again for a restored tab that has not
        // woken and so has no document title to read.
        if let page = ((navigationPending ? lastAttemptedURL : webView?.url) ?? url)
            .flatMap(InternalPage.init(url:)) {
            title = page.title
            titledURL = nil
        } else if navigationPending, let lastAttemptedURL {
            // Loading the page the title already names (a reload, a closed tab
            // reopened) keeps it; anywhere else, say where the tab is going.
            guard lastAttemptedURL != titledURL else { return }
            title = strippedScheme(lastAttemptedURL)
            titledURL = nil
        } else if let webTitle = webView?.title, !webTitle.isEmpty {
            titledURL = titleDocumentURL ?? url
            title = webTitle
        } else if restoringSession {
            // The persisted title outranks the raw URL of a session still being
            // restored; a commit clears the flag and re-derives it (TASK-45).
        } else if let displayURL = webView?.url ?? lastAttemptedURL ?? url {
            // `url` is the fallback for a woken web view that has nothing to
            // report — an extension page waiting for its context — now that
            // `wake()` no longer seeds `lastAttemptedURL` (TASK-45).
            // A page whose process died has no URL of its own any more: it is
            // the tab's committed `url`. `lastAttemptedURL` still names the
            // address a load redirected from, which is not a different page.
            guard displayURL != titledURL, webView?.url != nil || url != titledURL else { return }
            title = strippedScheme(displayURL)
            titledURL = nil
        } else if !isSleeping {
            title = "New Tab"
            titledURL = nil
        }
    }

    var displayHost: String {
        // `detour://history/` has a host, but "history" is not what the faux
        // address bar should read: an internal page goes by its name (TASK-86).
        if let page = url.flatMap(InternalPage.init(url:)) { return page.title }
        // A local file has no host: it goes by its file name (TASK-421); the
        // hover card shows the whole path.
        if let url, LocalFile.isFileURL(url) { return url.lastPathComponent }
        // An IPv6 literal reads as it is typed, `[::1]`, not `::1` (TASK-198).
        guard let host = url?.authorityHost else { return "" }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// The URL of the document the web view's title belongs to. Not
    /// `webView.url`: while a navigation the page started (a link, Back) is
    /// still provisional, that is already the destination and the title still
    /// the old document's. WebKit changes `_committedURL` (WKWebViewPrivate)
    /// and the title in one transaction, at commit and at a same-document
    /// navigation such as a `replaceState` (TASK-227).
    private var titleDocumentURL: URL? {
        guard let webView else { return nil }
        guard webView.responds(to: Self.committedURLSelector) else { return webView.url }
        return webView.value(forKey: "_committedURL") as? URL
    }

    private static let committedURLSelector = NSSelectorFromString("_committedURL")

    private func strippedScheme(_ url: URL) -> String {
        var str = url.absoluteString
        for prefix in ["https://www.", "http://www.", "https://", "http://"] {
            if str.hasPrefix(prefix) {
                str = String(str.dropFirst(prefix.count))
                break
            }
        }
        return str
    }
}

// MARK: - Unclaimed web views

/// The navigation delegate of a web view no window has claimed yet. A tab
/// opened in the background — Cmd+click, "Open in New Tab", an extension's
/// `tabs.create({active: false})` — loads before any window installs itself as
/// delegate (`wireOwnedWebView` does that on claim), and with none WebKit uses
/// the configuration's default preferences: the per-site content blocker
/// switch would never be consulted for that page (TASK-69). Besides the policy
/// decision that carries the preferences, only the tab's own bookkeeping is
/// implemented — what the window forwards once it owns the web view. The
/// commit: without it a background load that stalls (hidden web views can stay
/// loading until first shown) kept the URL as its title until the load
/// finished (TASK-114). The provisional failure: without it a failing
/// background load never showed the error page (TASK-122). Every other
/// callback stays at WebKit's default, exactly as with no delegate; a window
/// replaces this the moment it claims the tab and hands it back when it closes
/// while still owning the web view (`releaseOwnedWebViewHandlers`) — the
/// delegate reference is weak, and a dead window would otherwise leave the web
/// view with no delegate at all until another window claims it.
extension BrowserTab: WKNavigationDelegate {
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 preferences: WKWebpagePreferences) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
        if navigationAction.targetFrame?.isMainFrame == true { didReceiveMainFrameNavigationPolicyRequest() }
        guard authorizesNavigation(navigationAction, in: webView) else { return (.cancel, preferences) }
        // The window's rule (TASK-205): an `<a download>` downloads rather
        // than navigating, through `navigationAction:didBecome:` below.
        if navigationAction.shouldPerformDownload { return (.download, preferences) }
        if navigationAction.targetFrame?.isMainFrame == true, let profile = owningProfile {
            ContentBlockerManager.shared.configure(preferences,
                                                   forNavigationTo: navigationAction.request.url,
                                                   profile: profile)
        }
        return (.allow, preferences)
    }

    /// Mirrors `BrowserWindowController`'s `didCommit`: an error page is not a
    /// page the tab is showing.
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        nowPlayingDocumentDidCommit()
        if webView.url?.scheme == ErrorPage.scheme { return }
        didCommitNavigation()
    }

    /// Mirrors `BrowserWindowController`'s failure handler: a failing
    /// background load otherwise never shows the error page, and selecting the
    /// tab later does not surface it (TASK-122). Which failures are ignored is
    /// the tab's business (`didFailProvisionalNavigation(error:)`).
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
                 withError error: Error) {
        didFailProvisionalNavigation(error: error)
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        didStartProvisionalNavigation()
    }

    /// The window's rule (TASK-205): without it WebKit's default shows what it
    /// can and drops the rest, so a background tab opened on a download link
    /// (Cmd+click) never downloaded and was left empty.
    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        switch BrowserWindowController.responseHandling(for: navigationResponse) {
        case .extensionPackage:
            let url = navigationResponse.response.url
            let scope = downloadScope
            let sourceProfileID = spaceID.flatMap { TabStore.shared.space(withID: $0) }?.profileID
            DispatchQueue.main.async {
                BrowserWindowController.downloadAndOfferCRX(from: url, scope: scope,
                                                            sourceProfileID: sourceProfileID) {}
            }
            DownloadOpenedTab.navigationBecameDownload(in: self)
            return .cancel
        case .download:
            return .download
        case .show:
            return .allow
        }
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        startDownload(download, from: navigationResponse.response.url)
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        startDownload(download, from: navigationAction.request.url)
    }

    /// `WKNavigationDelegatePrivate` (macOS 12+): Download Linked File or
    /// Download Image from the context menu (TASK-324).
    @objc(_webView:contextMenuDidCreateDownload:)
    func webView(_ webView: WKWebView, contextMenuDidCreateDownload download: WKDownload) {
        // Not a navigation: the tab keeps its page, so it is not closed as a
        // tab opened for a download would be.
        listDownload(download, from: download.originalRequest?.url)
    }

    /// A download started in a web view no window has claimed: listed in the
    /// windows of the tab's space (a Private space's own list), as a window
    /// would list it, with no animation since no window shows the tab.
    private func startDownload(_ download: WKDownload, from sourceURL: URL?) {
        listDownload(download, from: sourceURL)
        DownloadOpenedTab.navigationBecameDownload(in: self)
    }

    private func listDownload(_ download: WKDownload, from sourceURL: URL?) {
        download.delegate = DownloadManager.shared
        DownloadManager.shared.handleNewDownload(download, sourceURL: sourceURL, scope: downloadScope)
    }

    /// The download list of the windows that show this tab's space.
    private var downloadScope: DownloadScope {
        guard let space = spaceID.flatMap({ TabStore.shared.space(withID: $0) }), space.isIncognito else { return .normal }
        return .incognito(spaceID: space.id)
    }

    /// `WKNavigationDelegatePrivate`: WebKit's responsiveness timer, started by
    /// a load request or an input event, ran out (three seconds).
    @objc(_webViewWebProcessDidBecomeUnresponsive:)
    func webViewWebProcessDidBecomeUnresponsive(_ webView: WKWebView) {
        webProcessDidBecomeUnresponsive()
    }

    /// `WKNavigationDelegatePrivate`. Also sent when the view is hidden, with
    /// the process as blocked as before.
    @objc(_webViewWebProcessDidBecomeResponsive:)
    func webViewWebProcessDidBecomeResponsive(_ webView: WKWebView) {
        webProcessDidBecomeResponsive()
    }
}

