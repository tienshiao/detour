import AppKit
import WebKit
import Combine

extension Notification.Name {
    static let webViewOwnershipChanged = Notification.Name("webViewOwnershipChanged")
}

class BrowserWindowController: NSWindowController {
    private let splitViewController = NSSplitViewController()
    /// The split view hosting the sidebar and content split items — what tests reach for.
    var sidebarSplitView: NSSplitView { splitViewController.splitView }
    let tabSidebar = TabSidebarViewController()
    /// The sidebar's tab hover card (TASK-190).
    let hoverCard = TabHoverCardController()
    let contentContainerView = NSView()
    var sidebarItem: NSSplitViewItem!
    private var contentItem: NSSplitViewItem!
    private var sidebarCollapseObservation: NSKeyValueObservation?
    /// Sidebar mode (pinned vs auto-hidden) and hover state; see
    /// `SidebarVisibilityState`. Mutated only through `handleSidebarEvent`.
    private(set) var sidebarVisibility = SidebarVisibilityState()
    /// The timers behind the reducer's `startHoverGrace` and `scheduleAutoHide`,
    /// and the pointer sample that runs while the sidebar is hover-revealed
    /// (TASK-169). All three are scheduled in the default run loop mode only,
    /// so none fires while AppKit tracks a menu, a drag session or a control:
    /// the sidebar does not collapse under an open context menu or under a
    /// tab being dragged out of it.
    private var sidebarHoverGraceTimer: Timer?
    private var sidebarAutoHideTimer: Timer?
    private var sidebarPointerSampleTimer: Timer?
    /// The reveal grace period and the hide delay (the same length), and how
    /// often the pointer is sampled meanwhile. Variables so that tests can
    /// shorten them; nothing else sets them.
    var sidebarHoverDelay: TimeInterval = 0.5
    var sidebarPointerSampleInterval: TimeInterval = 0.25
    /// Test seam: stands in for the real pointer (position and buttons) when
    /// the window asks whether the pointer is over the sidebar.
    var sidebarPointerProbeForTesting: (() -> Bool)?
    private var hasSettledInitialFocus = false
    /// Popovers shown on this window that have not reported closing (see
    /// `popoverDidShow`). Held weakly and re-checked against `isShown`
    /// (`refreshSidebarPopoverHold`), so a `didClose` that never arrives
    /// cannot hold the sidebar open.
    private let sidebarHoldingPopovers = NSHashTable<NSPopover>.weakObjects()

    var selectedTabID: UUID? {
        // What this window shows decides what its now-playing bar may show.
        didSet { if selectedTabID != oldValue { scheduleNowPlayingUpdate() } }
    }
    /// The now-playing bar's per-window state (TASK-192).
    let nowPlaying = NowPlayingWindowState()
    /// Detour's own back swipe (TASK-325).
    let navigationSwipe = NavigationSwipeWindowState()
    private var activeTabSubscriptions = Set<AnyCancellable>()
    private var snapshotImageView: NSImageView?
    /// Whether this window shows the selected tab's snapshot (another window
    /// hosts its web view).
    var isShowingSnapshot: Bool { snapshotImageView?.superview != nil }
    /// Whether this window currently displays the selected tab's live web view.
    /// Derived from the view hierarchy — a container can only be parented in one
    /// window at a time — so it cannot drift out of sync with reality. Split
    /// panes sit one level deeper (inside `hostedSplitView`), hence descendant.
    private var ownsWebView: Bool {
        guard let container = selectedTab?.webViewContainer else { return false }
        return container.isDescendant(of: contentContainerView)
    }

    /// Hosts the two pane containers when the selected tab is in a split group.
    private var hostedSplitView: NSSplitView?
    /// Per-group memory of the last focused pane, so re-selecting a split row
    /// returns focus to the member the user was last in (default: left pane).
    var lastFocusedSplitMember: [UUID: UUID] = [:]
    /// Control+Tab MRU switching (TASK-108); set up once the window exists.
    var recentTabSwitcher: RecentTabSwitcher?
    private var splitFractionCommit: DispatchWorkItem?
    private var isApplyingSplitLayout = false
    /// Stored fraction that couldn't be applied yet because the split view had
    /// no geometry at claim time (e.g. window restore selects a split before
    /// the first layout pass); applied on the first real resize instead of
    /// letting the 50/50 default get committed over the persisted value.
    private var pendingSplitFraction: Double?
    private var localSnapshot: NSImage?
    private weak var pipContentView: NSView?
    /// True while a close gesture settles selection off the tab it is about to
    /// close (`settlingSelectionForClose`). `selectTab` then skips the
    /// switch-away picture-in-picture: the close tears down the web view a
    /// moment later, so PiP would start and vanish mid-animation.
    private var selectionLeavesClosingTab = false
    /// One-shot: the next split-hosting claim animates the panes into place.
    /// Set by the split-creation gestures (drop or menu — the sidebar-delegate
    /// extension, hence not private) right before the store mutation whose
    /// observers re-claim this window's content, so only user-witnessed
    /// formation animates — never focus-transfer or convergence re-claims.
    var animateNextSplitClaim = false
    /// One-shot mirror of `animateNextSplitClaim` for the dissolve direction:
    /// the next single-hosting claim that collapses a hosted split animates.
    /// Set by the separation gestures (context menu or member drag-out).
    var animateNextSplitSeparation = false
    /// Cosmetic veneer that plays the split formation OR separation animation
    /// ABOVE the real (already final) content layout. The claim path re-runs
    /// within a tick of a split drop (deferred sidebar selection restore →
    /// selectTab), so animating the live views is impossible — the veneer
    /// survives those idempotent re-claims and is removed on completion or
    /// when hosting moves to different content. `memberIDs` identifies what
    /// the veneer plays for: the member pair for formation, `[continuingID]`
    /// for separation.
    private var splitRevealOverlay: NSView?
    private var splitRevealOverlayMemberIDs: [UUID] = []

    private let findBar = FindBarView()
    private var findBarTopConstraint: NSLayoutConstraint?
    /// The hosted panes' `$url` sinks that keep each pane's dev toolbar
    /// current (TASK-186.2); rebuilt on every claim, dropped with the content.
    var devToolbarSubscriptions = Set<AnyCancellable>()
    let dragHandle = WindowDragView()
    private let linkStatusBar = LinkStatusBar()
    private let emptyStateLabel: NSTextField = {
        let label = NSTextField(labelWithString: "A rare moment of tab peace.")
        label.font = .systemFont(ofSize: 16, weight: .medium)
        label.textColor = .tertiaryLabelColor
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        label.isHidden = true
        return label
    }()
    /// The window shows its empty state (no tab selected). The label is only
    /// visible while this holds and the command palette is closed: the palette
    /// centers on the whole window, the label on the content area, so the two
    /// would sit half a sidebar apart (TASK-297).
    private var isShowingEmptyState = false {
        didSet { updateEmptyStateLabelVisibility() }
    }
    /// The empty-state line is on screen (for tests).
    var isEmptyStateLabelVisible: Bool { !emptyStateLabel.isHidden }
    let toastManager = ToastManager()
    /// Shows that an agent is connected through the automation endpoint
    /// (TASK-228.1); see BrowserWindowController+Automation.
    let automationIndicator = AutomationIndicatorView()
    var automationObserver: (any NSObjectProtocol)?
    private var webViewTopConstraint: NSLayoutConstraint?
    private lazy var findSession = FindInPageSession(bar: findBar)

    private(set) var commandPaletteView: CommandPaletteView?
    var commandPaletteNavigatesInPlace = false

    /// The window has closed (`windowWillClose`): the single answer to whether
    /// this window is open. Neither AppKit's window lists nor AppDelegate's
    /// `windowControllers` registry are asked that question (TASK-314).
    /// Closing takes the controller off the store's observers and the
    /// notification center, but anything still holding it keeps the closed
    /// window in `NSApp.orderedWindows`, and `makeKeyAndOrderFront` would show
    /// it again, deaf to every tab change. Every list of open windows skips
    /// these: `browserWindowControllersFrontToBack`, `browserWindowsByRecency`,
    /// the extension window lists (`isOpenForExtensions`) and the few direct
    /// `orderedWindows` reads.
    private(set) var hasClosed = false

    /// The last click in this window's web content (TASK-324): a download
    /// that starts soon after flies from it (`DownloadFlightStart`).
    private(set) var lastWebContentClick: WebContentClick?
    private var webContentClickMonitor: Any?
    private var automationInputObserver: (any NSObjectProtocol)?

    /// Notes every left and right click on a web view in the content area
    /// (Download Linked File comes from a right click); a click on the find
    /// bar, the drag handle or a snapshot is not one. A window event monitor,
    /// not a `BrowserWebView.mouseDown` override: WebKit takes a left click in
    /// a subview of the web view, so the override never saw one (found at
    /// runtime, TASK-324).
    private func installWebContentClickMonitor() {
        webContentClickMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            self?.noteWebContentClick(event)
            return event
        }
        // The automation endpoint hands its clicks to the views themselves,
        // which no local monitor sees; it announces them instead (TASK-228.1).
        automationInputObserver = NotificationCenter.default.addMainObserver(
            forName: AutomationInput.didDeliverEventNotification, object: window
        ) { [weak self] notification in
            guard let event = notification.userInfo?[AutomationInput.eventKey] as? NSEvent,
                  event.type == .leftMouseDown || event.type == .rightMouseDown else { return }
            self?.noteWebContentClick(event)
        }
    }

    private func noteWebContentClick(_ event: NSEvent) {
        guard let window, event.window === window else { return }
        let content = contentContainerView
        if let container = content.superview,
           let hit = content.hitTest(container.convert(event.locationInWindow, from: nil)),
           sequence(first: hit, next: \.superview).contains(where: { $0 is WKWebView }) {
            // Timed on the clock `triggerDownloadAnimation` reads, not
            // `event.timestamp`: the two need not share a base.
            lastWebContentClick = WebContentClick(point: event.locationInWindow,
                                                  time: ProcessInfo.processInfo.systemUptime)
        }
    }
    private var splitScrimView: NSView?
    private var contentScrimView: NSView?
    /// Transparent content-area overlay for split edge drops, present only while a
    /// local sidebar tab drag session is active (see SplitDropZoneView).
    private var splitDropZoneView: SplitDropZoneView?

    private(set) var isIncognito = false
    private var incognitoSpaceID: UUID?
    /// Which downloads this window starts, lists and badges (TASK-148): a
    /// Private window's own, a normal window's the shared normal list. Keyed on
    /// the space the window was created with, so it still answers while the
    /// window closes and the space is already gone.
    var downloadScope: DownloadScope {
        incognitoSpaceID.map { .incognito(spaceID: $0) } ?? .normal
    }
    /// Asks whether to close this Private window although downloads of its
    /// own are still running; true goes ahead and cancels them (TASK-156). A
    /// variable so a test answers instead of a modal alert.
    var confirmClosingWithPrivateDownloads: @MainActor (PrivateDownloadClosePolicy.Prompt) -> Bool =
        BrowserWindowController.runPrivateDownloadCloseAlert

    /// The link menu item the user just chose, until `createWebViewWith`
    /// consumes it; nil for a page's own new-window request.
    var contextMenuLinkAction: ContextMenuLinkAction?

    /// Set while this window inserts tabs it is about to select (a split opened
    /// from a link or a Peek): the collapsed sidebar's "Opened new tab in
    /// background" toast is wrong for them, and would fire once per pane.
    var suppressesBackgroundTabToast = false

    /// Where Copy URL writes; a test substitutes a private pasteboard so it
    /// never clobbers the user's clipboard.
    var urlPasteboard: NSPasteboard = .general

    /// Where the dev toolbar's captures go (TASK-186.3): the clipboard, and
    /// the folder an Option-click saves to (Downloads, as for downloads). A
    /// test or harness substitutes its own so the user's are left alone.
    var capturePasteboard: NSPasteboard = .general
    var captureSaveDirectory: () -> URL = { DownloadManager.shared.downloadsDirectory }

    /// What the dev toolbar's Web Inspector buttons drive (TASK-186.4); a
    /// test substitutes a recorder.
    var webInspectorToggler: WebInspectorToggling = WebInspectorToggler.shared

    /// Runs `body` with the background-tab toast off; see
    /// `suppressesBackgroundTabToast`.
    func withoutBackgroundTabToast<T>(_ body: () -> T) -> T {
        let previous = suppressesBackgroundTabToast
        suppressesBackgroundTabToast = true
        defer { suppressesBackgroundTabToast = previous }
        return body()
    }

    var peekOverlayView: PeekOverlayView?
    /// Funnels this window's activation announcements to the extension
    /// contexts, deduped by identity (TASK-51).
    private let extensionActiveTabTracker = ExtensionActiveTabTracker()
    private var peekTabSubscriptions = Set<AnyCancellable>()
    private var displayTabSubscriptions = Set<AnyCancellable>()
    private var peekWebViewTopConstraint: NSLayoutConstraint?
    private var peekWebViewBottomConstraint: NSLayoutConstraint?
    private var peekWebViewLeadingConstraint: NSLayoutConstraint?
    private var peekWebViewTrailingConstraint: NSLayoutConstraint?

    var store: TabStore { TabStore.shared }

    override var undoManager: UndoManager? {
        store.undoManager
    }

    // MARK: - Per-window space state

    var activeSpaceID: UUID?

    var activeSpace: Space? {
        guard let activeSpaceID else { return nil }
        return store.space(withID: activeSpaceID)
    }

    var currentTabs: [BrowserTab] {
        activeSpace?.tabs ?? []
    }

    var selectedTab: BrowserTab? {
        guard let selectedTabID else { return nil }
        return activeSpace?.displayableTab(id: selectedTabID)
    }

    var displayTab: BrowserTab? {
        selectedTab?.peekTab ?? selectedTab
    }

    /// The tab extensions see as active — the presented Peek while one is up,
    /// otherwise the selected tab (TASK-51). `selectedTabID` is unaffected: it
    /// still names the focused pane / the peek's host; only what extensions
    /// call "active" follows the overlay. See `extensionActiveTab(selected:peekPresented:)`.
    var extensionActiveTab: BrowserTab? {
        Detour.extensionActiveTab(selected: selectedTab, peekPresented: peekOverlayView != nil)
    }

    /// Tell the extension contexts about this window's active tab when it has
    /// changed (TASK-51). Every path that can change it funnels through here;
    /// the tracker drops the repeats.
    func announceExtensionActiveTabIfChanged() {
        guard !holdsExtensionActivation else { return }
        extensionActiveTabTracker.announce(extensionActiveTab, in: activeSpace?.profile)
    }

    /// Set only inside `holdingExtensionActivation`.
    private var holdsExtensionActivation = false

    /// Runs `body` with this window's activation announcements held, then
    /// makes the one `body` led to. Quick Detour's Open in (TASK-193.3) selects
    /// the page it hands over and announces its move inside, so the contexts
    /// hear `tabs.onDetached` / `onAttached` before `tabs.onActivated`, as
    /// for a tab dragged between windows — and the move is announced while
    /// the window has the tab selected, which WebKit needs to list it at all
    /// (a window with nothing selected reports no tabs, so the attach would
    /// carry no position).
    func holdingExtensionActivation(_ body: () -> Void) {
        let wasHeld = holdsExtensionActivation
        holdsExtensionActivation = true
        body()
        holdsExtensionActivation = wasHeld
        announceExtensionActiveTabIfChanged()
    }

    /// Autosave names of the window frame and of the sidebar split view. Scoped
    /// to the data directory so only a default-data-directory run touches the
    /// keys the production app restores from (TASK-41).
    nonisolated static let frameAutosaveName = UserDefaultsScope.autosaveName("BrowserWindow")
    nonisolated static let splitViewAutosaveName = UserDefaultsScope.autosaveName("BrowserSplitView")

    convenience init(incognito: Bool) {
        let screenFrame = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let defaultWidth = min(screenFrame.width * 0.8, 1600)
        let defaultHeight = min(screenFrame.height * 0.85, 1100)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: defaultWidth, height: defaultHeight),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.minSize = NSSize(width: 600, height: 400)
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true

        if incognito {
            window.appearance = NSAppearance(named: .darkAqua)
            window.backgroundColor = NSColor(white: 0.12, alpha: 1)
        }

        self.init(window: window)
        self.isIncognito = incognito

        if let parentWindow = NSApp.keyWindow,
           parentWindow.windowController is BrowserWindowController {
            var frame = parentWindow.frame
            let cascadeOffset: CGFloat = 22
            frame.origin.x += cascadeOffset
            frame.origin.y -= cascadeOffset
            window.setFrame(frame, display: false)
        } else if !incognito {
            window.setFrameAutosaveName(BrowserWindowController.frameAutosaveName)
        }

        setupToolbar()
        setupSplitView()
        setupDragHandle()
        setupFindBar()
        setupLinkStatusBar()
        setupAutomationIndicator()

        window.delegate = self
        setupRecentTabSwitcher(for: window)

        store.addObserver(self)
        DownloadManager.shared.addObserver(self)

        if incognito {
            let space = store.addIncognitoSpace()
            incognitoSpaceID = space.id
            activeSpaceID = space.id
            tabSidebar.isIncognito = true
            tabSidebar.activeSpaceID = activeSpaceID
            tabSidebar.tabs = currentTabs
            tabSidebar.tintColor = space.color
            tabSidebar.updateSpaceButtons(spaces: [space], activeSpaceID: space.id)
            deselectAllTabs()
            window.title = "Private Browsing"
        } else {
            tabSidebar.activeSpaceID = activeSpaceID
            tabSidebar.pinnedFolders = activeSpace?.pinnedFolders ?? []
            tabSidebar.pinnedEntries = activeSpace?.pinnedEntries ?? []
            tabSidebar.tabs = currentTabs

            // Apply initial space UI
            if let space = activeSpace {
                tabSidebar.tintColor = space.color
            }
            tabSidebar.updateSpaceButtons(spaces: store.spaces, activeSpaceID: activeSpaceID)
        }

        installWebContentClickMonitor()

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleWebViewOwnershipChanged(_:)),
            name: .webViewOwnershipChanged,
            object: nil
        )
        NotificationCenter.default.addObserver(self, selector: #selector(nowPlayingDidChange(_:)),
                                               name: BrowserTab.nowPlayingDidChangeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(popoverDidShow(_:)),
                                               name: NSPopover.didShowNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(popoverDidClose(_:)),
                                               name: NSPopover.didCloseNotification, object: nil)

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleExtensionTabShouldSelect(_:)),
            name: ExtensionManager.tabShouldSelectNotification,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleExtensionsDidChange),
            name: ExtensionManager.extensionsDidChangeNotification,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleExtensionPopupOpenURL(_:)),
            name: ExtensionManager.popupOpenURLNotification,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleExtensionActionDidChange(_:)),
            name: ExtensionManager.extensionActionDidChangeNotification,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleTabRestoredByUndo(_:)),
            name: .tabRestoredByUndo,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSpaceTabsNeedRehost(_:)),
            name: .spaceTabsNeedRehost,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleExtensionPinStateDidChange),
            name: ExtensionManager.extensionPinStateDidChangeNotification,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSiteSettingsDidChange(_:)),
            name: SiteSettingsStore.didChangeNotification,
            object: SiteSettingsStore.shared
        )

        // An undo of Add Space or a redo of Delete Space that routes refused
        // (TASK-191.1): the frontmost browser window explains why.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleSpaceDeletionBlocked(_:)),
            name: TabStore.spaceDeletionBlockedNotification,
            object: store
        )

        // A window coming back from occluded (app switch, another window covering
        // it, Mission Control) shows its panes again without any claim running,
        // and each such hide -> show strands IOSurfaces in the GPU process's pool
        // (TASK-104) — so it counts against the tabs' show budget.
        wasWindowVisible = window.occlusionState.contains(.visible)
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleWindowOcclusionStateChanged),
            name: NSWindow.didChangeOcclusionStateNotification,
            object: window
        )
    }

    /// Previous value of the window's `.visible` occlusion flag, so only
    /// not-visible -> visible transitions count as a show (the notification also
    /// fires for other occlusion changes, and for visible -> hidden).
    private var wasWindowVisible = false

    @objc private func handleWindowOcclusionStateChanged(_ notification: Notification) {
        guard let window else { return }
        let isVisible = window.occlusionState.contains(.visible)
        defer { wasWindowVisible = isVisible }
        guard isVisible, !wasWindowVisible, ownsWebView else { return }
        // Only this window's own live panes: a window showing a snapshot has no
        // web view on screen. A peek is not counted — it never sleeps on its
        // own (it is parked with its host), so its count would never be read.
        for tab in selectedTab.map(splitMembers(of:)) ?? [] where tab.webView != nil {
            tab.noteShown()
        }
    }

    @objc private func handleExtensionActionDidChange(_ notification: Notification) {
        guard let extensionID = notification.userInfo?["extensionID"] as? String,
              let ext = ExtensionManager.shared.extension(withID: extensionID) else { return }
        let image = ExtensionManager.iconImage(for: extensionID, ext: ext)
        tabSidebar.fauxAddressBar.updatePinnedExtensionIcon(extensionID: extensionID, image: image)
    }

    @objc private func handleTabRestoredByUndo(_ notification: Notification) {
        guard let tabID = notification.userInfo?["tabID"] as? UUID,
              let spaceID = notification.userInfo?["spaceID"] as? UUID,
              spaceID == activeSpaceID else { return }
        selectTab(id: tabID)
    }

    /// After something slept the space's tabs so they would be rebuilt from a
    /// different configuration — a profile swap, or an extension context reload
    /// that moved its pages to a new origin — re-select this window's own
    /// displayed tab so each window keeps its place and wakes it against the new
    /// configuration. Falls back to the space's selection when our tab no longer
    /// resolves — e.g. it was a favorite backing tab the swap deactivated — and
    /// clears the pane when nothing resolves, rather than keeping a selection
    /// that points at a torn-down tab.
    /// Windows on other spaces need nothing: their tabs wake when displayed.
    ///
    /// When the poster names the affected tabs (`userInfo["tabIDs"]`), a window
    /// whose displayed tab (or split partner) is not among them is left alone:
    /// `selectTab` is not a no-op for an untouched live tab (it re-parents the
    /// content views, dismisses the palette, cycles PiP and re-announces the
    /// activation to every extension).
    @objc private func handleSpaceTabsNeedRehost(_ notification: Notification) {
        guard let spaceID = notification.userInfo?["spaceID"] as? UUID,
              spaceID == activeSpaceID else { return }
        if let tabIDs = notification.userInfo?["tabIDs"] as? Set<UUID> {
            var displayed: [UUID] = []
            if let selectedTabID {
                displayed.append(selectedTabID)
                if let space = activeSpace,
                   let group = store.splitGroup(containing: selectedTabID, in: space) {
                    displayed.append(contentsOf: group.members.map(\.id))
                }
            }
            guard displayed.contains(where: tabIDs.contains) else { return }
        }
        let candidates = [selectedTabID, activeSpace?.selectedTabID].compactMap { $0 }
        if let id = candidates.first(where: displayableTab(id:)) {
            selectTab(id: id)
        } else if selectedTabID != nil {
            deselectAllTabs()
        }
    }

    /// Whether an ID resolves to a tab this window could display — the same
    /// lookup the guard in `selectTab(id:)` uses.
    private func displayableTab(id: UUID) -> Bool {
        activeSpace?.displayableTab(id: id) != nil
    }

    @objc private func handleExtensionPopupOpenURL(_ notification: Notification) {
        // Nor a local file (TASK-421): `addTab(in:url:)` refuses both, which
        // would leave an empty tab selected.
        guard let url = notification.userInfo?["url"] as? URL, !InternalPage.isInternal(url),
              !LocalFile.isFileURL(url) else { return }
        guard let space = activeSpace else { return }
        let tab = store.addTab(in: space, url: url)
        selectTab(id: tab.id)
    }

    @objc private func handleExtensionsDidChange() {
        updatePinnedExtensionIcons()
    }

    @objc private func handleExtensionPinStateDidChange() {
        updatePinnedExtensionIcons()
    }

    @objc private func contentContainerFrameDidChange() {
        removeSplitRevealOverlay()
        navigationSwipeContentWillChange()
    }

    /// Isolated: it tears down main-actor state; the object is released on
    /// the main thread in practice, and the teardown hops there otherwise.
    isolated deinit {
        // A controller released without its window closing (tests) still
        // drops its app-wide click monitor.
        if let webContentClickMonitor { NSEvent.removeMonitor(webContentClickMonitor) }
        store.removeObserver(self)
        DownloadManager.shared.removeObserver(self)
        NotificationCenter.default.removeObserver(self)
    }

    // MARK: - Space Switching (per-window)

    func setActiveSpace(id: UUID, selectTab: Bool = true) {
        guard let space = store.space(withID: id), activeSpaceID != id else { return }

        // Save current tab selection for the old space
        activeSpace?.selectedTabID = selectedTabID
        // The old space's tab leaves the screen here, and `selectTab` below
        // cannot stamp it: once `activeSpaceID` moves, `selectedTab` resolves in
        // the new space. Unstamped it would count as on screen and never sleep.
        if let outgoing = selectedTab {
            stampDeselected(outgoing)
        }

        hidePeekUI()

        activeSpaceID = id
        tabSidebar.activeSpaceID = id
        if !isIncognito {
            store.lastActiveSpaceID = id
            store.noteSpaceUsed(id)
        }

        tabSidebar.resetState(pinnedEntries: space.pinnedEntries, pinnedFolders: space.pinnedFolders, tabs: space.tabs)
        tabSidebar.tintColor = space.color
        if let profile = space.profile {
            tabSidebar.updateFavorites(profile.favorites, selectedTabID: selectedTabID)
        }
        tabSidebar.updateSpaceButtons(spaces: store.spaces, activeSpaceID: id)

        if selectTab {
            // Restore the new space's selected tab — including a favourite's
            // backing tab, which lives on the profile (TASK-54).
            if let tab = space.tabToSelectOnEntry() {
                self.selectTab(id: tab.id)
            } else {
                deselectAllTabs()
            }
        } else {
            deselectAllTabs()
        }

        // A palette still open here (selecting a tab dismisses it; a space
        // with none to select does not, e.g. Next Space into an empty one)
        // must stop offering the old space's profile (TASK-209).
        if let palette = commandPaletteView {
            scopeCommandPalette(palette)
            palette.reloadSuggestions()
        }

        // Update pinned extension icons for the new profile
        updatePinnedExtensionIcons()

        store.scheduleSave()
    }

    @objc func nextSpace(_ sender: Any?) { navigateSpace(offset: 1) }

    @objc func previousSpace(_ sender: Any?) { navigateSpace(offset: -1) }

    private func navigateSpace(offset: Int) {
        let list = store.nonIncognitoSpaces
        guard let activeID = activeSpaceID,
              let i = list.firstIndex(where: { $0.id == activeID }) else { return }
        let target = i + offset
        guard target >= 0, target < list.count else { return }
        tabSidebar.animateToSpace(id: list[target].id)
    }

    private func canNavigateSpace(offset: Int) -> Bool {
        let list = store.nonIncognitoSpaces
        guard let activeID = activeSpaceID,
              let i = list.firstIndex(where: { $0.id == activeID }) else { return false }
        let target = i + offset
        return target >= 0 && target < list.count
    }

    @objc func selectNextTab(_ sender: Any?) { navigateTab(offset: 1) }

    @objc func selectPreviousTab(_ sender: Any?) { navigateTab(offset: -1) }

    /// The active space's rows in sidebar order, as keyboard stops (TASK-107).
    private func tabNavigationStops() -> [TabNavigationStop] {
        guard let space = activeSpace else { return [] }
        let pinnedItems = flattenPinnedTree(
            entries: space.pinnedEntries,
            folders: space.pinnedFolders,
            collapsedFolderIDs: Set(space.pinnedFolders.filter(\.isCollapsed).map(\.id)),
            selectedTabID: selectedTabID
        )
        // A dormant tile that cannot become a tab (TASK-34/37) is no stop:
        // selecting it only toasts and leaves the selection where it was, so
        // every later press would re-target it and the keyboard could never
        // step past it.
        return Detour.tabNavigationStops(pinnedItems: pinnedItems, tabItems: tabListItems(from: space.tabs))
            .filter { stop in
                guard case .pinnedEntry(let entryID) = stop.target, stop.tabIDs.isEmpty,
                      let entry = space.pinnedEntries.first(where: { $0.id == entryID }),
                      entry.tab == nil else { return true }
                return store.dormantTileRefusal(url: entry.pinnedURL, in: space.profile) == nil
            }
    }

    /// Selects the row `offset` stops away, through the same paths a click on
    /// that row takes — so a split focuses its remembered pane and a dormant
    /// pinned entry is activated.
    private func navigateTab(offset: Int) {
        guard let space = activeSpace,
              let stop = tabNavigationTarget(in: tabNavigationStops(), selectedTabID: selectedTabID, offset: offset)
        else { return }
        switch stop.target {
        case .pinnedEntry(let entryID):
            guard let index = space.pinnedEntries.firstIndex(where: { $0.id == entryID }) else { return }
            tabSidebar(tabSidebar, didSelectPinnedTabAt: index)
        case .tab(let tabID):
            guard let index = space.tabs.firstIndex(where: { $0.id == tabID }) else { return }
            tabSidebar(tabSidebar, didSelectTabAt: index)
        }
        // After the selection lands — a dormant pinned entry selects on the
        // next turn of the main queue.
        DispatchQueue.main.async { [weak self] in
            self?.tabSidebar.scrollSelectedRowToVisible()
        }
    }

    // Spaces › the first nine spaces (TASK-295). One action per position:
    // the key-equivalent fast path sends the action with the menu as sender,
    // so the position cannot come from the item.
    @objc func jumpToSpace1(_ sender: Any?) { jumpToSpace(position: 1) }
    @objc func jumpToSpace2(_ sender: Any?) { jumpToSpace(position: 2) }
    @objc func jumpToSpace3(_ sender: Any?) { jumpToSpace(position: 3) }
    @objc func jumpToSpace4(_ sender: Any?) { jumpToSpace(position: 4) }
    @objc func jumpToSpace5(_ sender: Any?) { jumpToSpace(position: 5) }
    @objc func jumpToSpace6(_ sender: Any?) { jumpToSpace(position: 6) }
    @objc func jumpToSpace7(_ sender: Any?) { jumpToSpace(position: 7) }
    @objc func jumpToSpace8(_ sender: Any?) { jumpToSpace(position: 8) }
    @objc func jumpToSpace9(_ sender: Any?) { jumpToSpace(position: 9) }

    /// Shows the space at `position` in Settings › Spaces order, as its
    /// Spaces menu item does; nothing when there is no space there (the
    /// shortcut is still swallowed: its command stays enabled) or in a
    /// Private window, which has no other space.
    func jumpToSpace(position: Int) {
        guard !isIncognito,
              let space = SpaceJump.target(ofPosition: position, in: store.nonIncognitoSpaces) else { return }
        tabSidebar.animateToSpace(id: space.id)
    }

    @objc func selectSpaceFromMenu(_ sender: NSMenuItem) {
        guard let id = sender.representedObject as? UUID else { return }
        tabSidebar.animateToSpace(id: id)
    }

    /// Move Tab to Space (TASK-320 AC #3; the palette's chip gives the space
    /// as `representedObject`): the selected tab, or its pinned entry, goes
    /// to that space by the sidebar's own Move to path. The palette lists
    /// only spaces the store would take the tab to; a move refused all the
    /// same (the profile changed meanwhile) explains itself as the
    /// sidebar's does.
    @objc func moveSelectedTabToSpace(_ sender: NSMenuItem) {
        guard let spaceID = sender.representedObject as? UUID, let space = activeSpace,
              let tabID = selectedTab?.id else { return }
        if let index = space.pinnedEntries.firstIndex(where: { $0.tab?.id == tabID }) {
            tabSidebar(tabSidebar, didRequestMoveTabAt: index, isPinned: true, toSpaceID: spaceID)
        } else if let index = space.tabs.firstIndex(where: { $0.id == tabID }) {
            tabSidebar(tabSidebar, didRequestMoveTabAt: index, isPinned: false, toSpaceID: spaceID)
        }
    }

    /// Split with Tab (TASK-320 AC #3; the palette's chip gives the tab as
    /// `representedObject`): the chosen tab joins the selected one in a split,
    /// to its right, by the sidebar's create-split path (Split with Next Tab
    /// for any tab of the space). The store refuses a pinned or grouped tab.
    @objc func splitSelectedTabWith(_ sender: NSMenuItem) {
        guard let tabID = sender.representedObject as? UUID, let space = activeSpace,
              let selectedID = selectedTab?.id, space.tabs.contains(where: { $0.id == selectedID }) else { return }
        tabSidebar(tabSidebar, didRequestCreateSplit: tabID, withTabID: selectedID, edge: .right)
    }

    @objc func openSpacesSettings(_ sender: Any?) {
        SettingsWindowController.shared.showSpacesPane()
    }

    /// Update pinned extension icons in the faux address bar for the current profile.
    func updatePinnedExtensionIcons() {
        guard let profileID = activeSpace?.profile?.id else {
            tabSidebar.fauxAddressBar.setPinnedExtensions([])
            return
        }
        let pinned = ExtensionManager.shared.pinnedExtensions(for: profileID)
        let items = pinned.map { ext in
            (id: ext.id, image: ExtensionManager.iconImage(for: ext.id, ext: ext))
        }
        tabSidebar.fauxAddressBar.setPinnedExtensions(items)
    }

    // MARK: - Setup

    /// An empty toolbar is required so that the traffic light buttons (close/minimize/zoom)
    /// are positioned inside the sidebar area rather than overlapping the content view.
    private func setupToolbar() {
        let toolbar = NSToolbar(identifier: "BrowserToolbar")
        toolbar.showsBaselineSeparator = false
        window?.toolbar = toolbar
        window?.toolbarStyle = .unified
    }

    private func setupSplitView() {
        tabSidebar.delegate = self
        hoverCard.host = self
        tabSidebar.hoverCard = hoverCard
        tabSidebar.fauxAddressBar.onCopyURL = { [weak self] in
            self?.copyCurrentURL(nil)
        }

        sidebarItem = NSSplitViewItem(sidebarWithViewController: tabSidebar)
        sidebarItem.minimumThickness = 200
        sidebarItem.maximumThickness = 350
        sidebarItem.canCollapse = true
        splitViewController.addSplitViewItem(sidebarItem)

        let contentVC = NSViewController()
        contentVC.view = contentContainerView
        contentContainerView.wantsLayer = true
        // The split veneer's cards animate toward frames captured at install;
        // ANY content-area resize (window resize, sidebar toggle/auto-hide)
        // would leave them misaligned over the retiled content — and the
        // separation veneer is opaque, so it would hide the live page — so
        // drop the cosmetic veneer on frame changes. A window-resize hook
        // alone misses the sidebar paths: collapsing the sidebar resizes this
        // view without touching the window frame.
        contentContainerView.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(contentContainerFrameDidChange),
                                               name: NSView.frameDidChangeNotification,
                                               object: contentContainerView)
        contentContainerView.addSubview(emptyStateLabel)
        NSLayoutConstraint.activate([
            emptyStateLabel.centerXAnchor.constraint(equalTo: contentContainerView.centerXAnchor),
            emptyStateLabel.centerYAnchor.constraint(equalTo: contentContainerView.centerYAnchor),
        ])
        toastManager.parentView = contentContainerView
        toastManager.topInset = { [weak self] size in self?.toastTopInset(toastSize: size) ?? ToastManager.defaultTopInset }
        contentItem = NSSplitViewItem(viewController: contentVC)
        splitViewController.addSplitViewItem(contentItem)

        splitViewController.splitView.autosaveName = BrowserWindowController.splitViewAutosaveName

        sidebarCollapseObservation = sidebarItem.observe(\.isCollapsed, options: [.new]) { [weak self] _, change in
            guard let collapsed = change.newValue else { return }
            // AppKit collapses split view items on the main thread.
            MainActor.assumeIsolated { self?.sidebarCollapsedStateChanged(collapsed, animated: true) }
        }

        // Loading the split view applies the autosave, which can restore a
        // collapsed sidebar; that arrives through the KVO observer above.
        splitViewController.view.frame = window?.contentView?.bounds ?? .zero
        splitViewController.view.autoresizingMask = [.width, .height]
        window?.contentView?.addSubview(splitViewController.view)
        window?.contentView?.wantsLayer = true

        // Safety net in case the restore happened without a KVO notification:
        // adopt the restored state so the mode matches what is on screen. The
        // reducer ignores it when the observer above already saw the restore.
        sidebarCollapsedStateChanged(sidebarItem.isCollapsed, animated: false)

        setupEdgeHoverTracking()
    }

    /// Mirrors the sidebar's collapsed state into the reducer — which attributes
    /// the change (own toggle/hover vs divider drag or autosave restore) and
    /// lets the mode follow external ones — and into the traffic lights, which
    /// are hidden while the sidebar is collapsed. The `isCollapsed` observer and
    /// the setup-time sync both go through here, so the two never disagree.
    private func sidebarCollapsedStateChanged(_ collapsed: Bool, animated: Bool) {
        if collapsed { hoverCard.dismiss() }
        handleSidebarEvent(.collapsedChanged(collapsed))
        setTrafficLightsHidden(collapsed, animated: animated)
    }

    private func setTrafficLightsHidden(_ hidden: Bool, animated: Bool) {
        let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        if hidden {
            for type in buttons {
                window?.standardWindowButton(type)?.isHidden = true
                window?.standardWindowButton(type)?.alphaValue = 0
            }
        } else {
            for type in buttons {
                let button = window?.standardWindowButton(type)
                button?.alphaValue = 0
                button?.isHidden = false
            }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = animated ? 0.25 : 0
                for type in buttons {
                    window?.standardWindowButton(type)?.animator().alphaValue = 1
                }
            }
        }
    }

    private func setupEdgeHoverTracking() {
        // Tracking only. The strip lies over the sidebar's (or, with the
        // sidebar hidden, the page's) leading edge, and a plain view there
        // takes every click in it — the left of the Downloads button, for one
        // (TASK-126). Tracking areas do not depend on hit-testing.
        let edgeView = ClickThroughView()
        edgeView.translatesAutoresizingMaskIntoConstraints = false
        splitViewController.view.addSubview(edgeView)
        NSLayoutConstraint.activate([
            edgeView.leadingAnchor.constraint(equalTo: splitViewController.view.leadingAnchor),
            edgeView.topAnchor.constraint(equalTo: splitViewController.view.topAnchor),
            edgeView.bottomAnchor.constraint(equalTo: splitViewController.view.bottomAnchor),
            edgeView.widthAnchor.constraint(equalToConstant: 20),
        ])
        let edgeArea = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: [Self.sidebarHoverZoneKey: SidebarHoverZone.edge.rawValue]
        )
        edgeView.addTrackingArea(edgeArea)

        let sidebarArea = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
            owner: self,
            userInfo: [Self.sidebarHoverZoneKey: SidebarHoverZone.sidebar.rawValue]
        )
        tabSidebar.view.addTrackingArea(sidebarArea)
    }

    /// The two tracking areas behind the hover reveal: the strip along the
    /// window's leading edge, and the sidebar itself.
    enum SidebarHoverZone: String {
        case edge, sidebar
    }

    private static let sidebarHoverZoneKey = "zone"

    func toggleSidebarAutoHide() {
        handleSidebarEvent(.toggle(isCollapsed: sidebarItem.isCollapsed))
    }

    /// Runs a sidebar visibility event through the pure reducer and applies
    /// its actions. Safe to re-enter: `setCollapsed` fires the `isCollapsed`
    /// KVO synchronously, but the state (including `expectedCollapsed`) is
    /// already updated, so the nested event is attributed to this window and
    /// yields no actions.
    private func handleSidebarEvent(_ event: SidebarVisibilityState.Event) {
        let actions = sidebarVisibility.reduce(event)
        for action in actions {
            switch action {
            case .setSafeAreaAdjusts(let adjusts):
                if #available(macOS 26.0, *) {
                    contentItem.automaticallyAdjustsSafeAreaInsets = adjusts
                }
            case .setCollapsed(let collapsed):
                if sidebarItem.isCollapsed != collapsed {
                    splitViewController.toggleSidebar(nil)
                }
            case .cancelAutoHide:
                sidebarAutoHideTimer?.invalidate()
                sidebarAutoHideTimer = nil
            case .startHoverGrace:
                sidebarHoverGraceTimer?.invalidate()
                sidebarHoverGraceTimer = Timer.scheduledMainTimer(withTimeInterval: sidebarHoverDelay,
                                                                  repeats: false) { [weak self] _ in
                    guard let self else { return }
                    self.sidebarHoverGraceTimer = nil
                    // With a button down the sidebar is kept for now; the
                    // sample looks again once the button is up.
                    self.handleSidebarEvent(.hoverGraceEnded(pointerInSidebar: self.sidebarPointerReading ?? true))
                }
            case .scheduleAutoHide:
                scheduleSidebarAutoHide()
            }
        }
        updateSidebarPointerSampling()
    }

    /// Hides a hover-revealed sidebar after the hover delay, unless the
    /// pointer comes back (or a popover opens) first. The reducer decides
    /// from where the pointer is when the delay elapses.
    private func scheduleSidebarAutoHide() {
        sidebarAutoHideTimer?.invalidate()
        sidebarAutoHideTimer = Timer.scheduledMainTimer(withTimeInterval: sidebarHoverDelay,
                                                        repeats: false) { [weak self] _ in
            guard let self else { return }
            self.sidebarAutoHideTimer = nil
            self.refreshSidebarPopoverHold()
            // With a button down the hide is put off, not dropped: the
            // reducer keeps the session and the sample starts the delay again.
            self.handleSidebarEvent(.hoverHide(isCollapsed: self.sidebarItem.isCollapsed,
                                               pointerInSidebar: self.sidebarPointerReading ?? true))
        }
    }

    // MARK: - Pointer sample

    /// Runs the pointer sample exactly while the reducer wants it: while the
    /// sidebar is hover-revealed. The hide must not hang on one `mouseExited`
    /// (TASK-169): AppKit sends none while a mouse button is down or a drag
    /// session is live, nor when the view under a still pointer changes.
    private func updateSidebarPointerSampling() {
        guard sidebarVisibility.watchesPointer else {
            sidebarPointerSampleTimer?.invalidate()
            sidebarPointerSampleTimer = nil
            return
        }
        guard sidebarPointerSampleTimer == nil else { return }
        let timer = Timer.scheduledMainTimer(withTimeInterval: sidebarPointerSampleInterval,
                                             repeats: true) { [weak self] timer in
            guard let self else { timer.invalidate(); return }
            self.sampleSidebarPointer()
        }
        timer.tolerance = sidebarPointerSampleInterval / 5
        sidebarPointerSampleTimer = timer
    }

    private func sampleSidebarPointer() {
        guard let inSidebar = sidebarPointerReading else { return }
        refreshSidebarPopoverHold()
        handleSidebarEvent(.pointerObserved(inSidebar: inSidebar))
    }

    /// What the hide rule is told about the pointer when the window looks for
    /// itself. `nil` while a mouse button is down: a press or drag that began
    /// in the sidebar keeps it, as it did when only exit events counted (AppKit
    /// sends none during one), and a hide in the middle of a drag in the page
    /// would resize the page under it.
    private var sidebarPointerReading: Bool? {
        if let probe = sidebarPointerProbeForTesting { return probe() }
        guard NSEvent.pressedMouseButtons == 0 else { return nil }
        return isPointerInSidebar
    }

    private func stopSidebarHoverTimers() {
        sidebarHoverGraceTimer?.invalidate()
        sidebarHoverGraceTimer = nil
        sidebarAutoHideTimer?.invalidate()
        sidebarAutoHideTimer = nil
        sidebarPointerSampleTimer?.invalidate()
        sidebarPointerSampleTimer = nil
    }

    // MARK: - Popover hold

    /// A popover on this window is on screen: keep a hover-revealed sidebar
    /// where it is until the popover closes (TASK-127). Every popover of the
    /// window counts, not only sidebar-anchored ones — `NSPopover` does not
    /// say what it is anchored to, and while the sidebar is hover-revealed
    /// the pointer is in it, so that is where a popover comes from.
    @objc private func popoverDidShow(_ notification: Notification) {
        guard let popover = notification.object as? NSPopover, isPopoverOnThisWindow(popover) else { return }
        sidebarHoldingPopovers.add(popover)
        refreshSidebarPopoverHold()
    }

    @objc private func popoverDidClose(_ notification: Notification) {
        guard let popover = notification.object as? NSPopover,
              sidebarHoldingPopovers.contains(popover) else { return }
        sidebarHoldingPopovers.remove(popover)
        refreshSidebarPopoverHold()
    }

    private func isPopoverOnThisWindow(_ popover: NSPopover) -> Bool {
        guard let window, let popoverWindow = popover.contentViewController?.view.window else { return false }
        return popoverWindow.parent === window
    }

    /// Brings the reducer's hold in line with the popovers that are really
    /// up. `didShow` and `didClose` call it, and so does every pointer sample
    /// and every elapsed hide delay: a popover that went away without a
    /// `didClose` stops holding the sidebar the next time anyone looks.
    func refreshSidebarPopoverHold() {
        // The space editor (TASK-289) holds a hover-revealed sidebar open
        // like a popover does: it is being typed into.
        var holding = tabSidebar.isSpaceEditorOpen
        for popover in sidebarHoldingPopovers.allObjects {
            if popover.isShown && isPopoverOnThisWindow(popover) {
                holding = true
            } else {
                sidebarHoldingPopovers.remove(popover)
            }
        }
        guard holding != sidebarVisibility.heldOpen else { return }
        handleSidebarEvent(holding ? .holdBegan : .holdEnded(pointerInSidebar: isPointerInSidebar))
    }

    private var isPointerInSidebar: Bool {
        if let probe = sidebarPointerProbeForTesting { return probe() }
        // A window that is off screen (hidden app, minimized, closed) has no
        // pointer in it: its hover session ends instead of being sampled on.
        guard let window, window.isVisible, !sidebarItem.isCollapsed else { return false }
        // The visible part only: while the sidebar slides in, its bounds
        // reach past the window's edge, and a pointer just outside the
        // window would count as being in it.
        let sidebarView = tabSidebar.view
        return sidebarView.visibleRect.contains(sidebarView.convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }

    override func mouseEntered(with event: NSEvent) {
        guard let zone = Self.sidebarHoverZone(of: event) else { return }
        sidebarHoverZoneEntered(zone)
    }

    override func mouseExited(with event: NSEvent) {
        guard let zone = Self.sidebarHoverZone(of: event) else { return }
        sidebarHoverZoneExited(zone)
    }

    private static func sidebarHoverZone(of event: NSEvent) -> SidebarHoverZone? {
        (event.trackingArea?.userInfo?[sidebarHoverZoneKey] as? String).flatMap(SidebarHoverZone.init(rawValue:))
    }

    /// What the tracking areas report, apart from the `NSEvent` plumbing:
    /// enter and exit events cannot be synthesized, so tests call these.
    func sidebarHoverZoneEntered(_ zone: SidebarHoverZone) {
        switch zone {
        case .edge:
            handleSidebarEvent(.hoverReveal(isCollapsed: sidebarItem.isCollapsed))
        case .sidebar:
            handleSidebarEvent(.pointerObserved(inSidebar: true))
        }
    }

    func sidebarHoverZoneExited(_ zone: SidebarHoverZone) {
        guard zone == .sidebar else { return }
        handleSidebarEvent(.pointerObserved(inSidebar: false))
    }

    private func setupDragHandle() {
        dragHandle.wantsLayer = true
        dragHandle.translatesAutoresizingMaskIntoConstraints = false
        contentContainerView.addSubview(dragHandle)
        NSLayoutConstraint.activate([
            dragHandle.topAnchor.constraint(equalTo: contentContainerView.topAnchor),
            dragHandle.leadingAnchor.constraint(equalTo: contentContainerView.leadingAnchor),
            dragHandle.trailingAnchor.constraint(equalTo: contentContainerView.trailingAnchor),
            dragHandle.heightAnchor.constraint(equalToConstant: 38),
        ])
    }

    private func setupFindBar() {
        findBar.delegate = self
        findBar.isHidden = true
        contentContainerView.addSubview(findBar)

        let top = findBar.topAnchor.constraint(equalTo: contentContainerView.topAnchor, constant: Self.findBarTopInset)
        findBarTopConstraint = top
        NSLayoutConstraint.activate([
            top,
            findBar.leadingAnchor.constraint(equalTo: contentContainerView.leadingAnchor, constant: 12),
        ])
    }

    private static let findBarTopInset: CGFloat = 12

    /// Moves the find bar down by the dev toolbar's height while a hosted
    /// pane's toolbar (TASK-186.2) lies under the find bar's spot, at the
    /// content area's top left, so the bar never covers the toolbar's controls.
    /// Geometric rather than "the focused pane": the find bar sits over the
    /// left pane of a split whichever pane is focused, and a side-docked
    /// inspector can move a toolbar out from under it.
    /// Skipped while the find bar is hidden; `showFindBar` places it.
    func updateFindBarPlacement() {
        guard !findBar.isHidden else { return }
        let bounds = contentContainerView.bounds
        let size = findBar.fittingSize
        let spot = NSRect(x: 12, y: bounds.maxY - Self.findBarTopInset - size.height,
                          width: size.width, height: size.height)
        let constant = Self.findBarTopInset + (devToolbarCovers(spot) ? DevToolbarLayout.height : 0)
        if findBarTopConstraint?.constant != constant { findBarTopConstraint?.constant = constant }
    }

    /// The toast sits at the content area's top right, which is on a dev
    /// toolbar's capture and inspector buttons when the pane there shows one:
    /// it goes below the toolbar then, so it never covers the button that
    /// just showed it (TASK-186.3). The spot is the toast's own size, so a
    /// long toast over a narrow right pane also clears the left pane's bar.
    func toastTopInset(toastSize: NSSize = NSSize(width: 28, height: 20)) -> CGFloat {
        let bounds = contentContainerView.bounds
        let spot = NSRect(x: bounds.maxX - ToastManager.trailingInset - toastSize.width,
                          y: bounds.maxY - ToastManager.defaultTopInset - toastSize.height,
                          width: toastSize.width, height: toastSize.height)
        return ToastManager.defaultTopInset + (devToolbarCovers(spot) ? DevToolbarLayout.height : 0)
    }

    /// Whether a hosted pane's dev toolbar lies under `spot` (in the content
    /// area's coordinates): the find bar and the toast then go below it.
    private func devToolbarCovers(_ spot: NSRect) -> Bool {
        hostedPaneTabs.contains { tab in
            guard let container = tab.webViewContainer, container.isShowingDevToolbar,
                  let toolbar = container.devToolbar else { return false }
            return toolbar.convert(toolbar.bounds, to: contentContainerView).intersects(spot)
        }
    }

    private var linkStatusBarConstraints: [NSLayoutConstraint] = []

    private func setupLinkStatusBar() {
        linkStatusBar.isHidden = true
        linkStatusBar.translatesAutoresizingMaskIntoConstraints = false
        anchorLinkStatusBar(to: contentContainerView)
    }

    /// Pins linkStatusBar to the bottom-left of `view` with a 4pt margin.
    /// When `view` is the active webView, the bar tracks the webView's bounds —
    /// so a docked Web Inspector shrinking the webView slides the bar up
    /// instead of letting it cover the inspector.
    private func anchorLinkStatusBar(to view: NSView) {
        NSLayoutConstraint.deactivate(linkStatusBarConstraints)
        linkStatusBarConstraints.removeAll()
        if linkStatusBar.superview !== view {
            view.addSubview(linkStatusBar, positioned: .above, relativeTo: nil)
        }
        linkStatusBarConstraints = [
            linkStatusBar.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -4),
            linkStatusBar.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 4),
            linkStatusBar.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, multiplier: 0.5),
            linkStatusBar.heightAnchor.constraint(equalToConstant: 22),
        ]
        NSLayoutConstraint.activate(linkStatusBarConstraints)
    }

    // MARK: - Find Bar Actions

    @objc func showFindBar(_ sender: Any?) {
        findBar.alphaValue = 0
        findBar.isHidden = false
        updateFindBarPlacement()
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.2
            findBar.animator().alphaValue = 1
        }
        findBar.focus()
    }

    @objc func findNext(_ sender: Any?) {
        if findBar.isHidden { showFindBar(sender) }
        let text = findBar.searchField.stringValue
        guard !text.isEmpty else { return }
        performFind(text, backwards: false)
    }

    @objc func findPrevious(_ sender: Any?) {
        if findBar.isHidden { showFindBar(sender) }
        let text = findBar.searchField.stringValue
        guard !text.isEmpty else { return }
        performFind(text, backwards: true)
    }

    @objc func dismissFindBar(_ sender: Any?) {
        findSession.reset()
        window?.makeFirstResponder(selectedTab?.webView)
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.15
            findBar.animator().alphaValue = 0
        }, onMain: { [weak self] in
            self?.findBar.isHidden = true
        })
    }

    func performFind(_ text: String, backwards: Bool) {
        guard let webView = selectedTab?.webView else { return }
        findSession.perform(text, backwards: backwards, in: webView)
    }


    // MARK: - Tab Selection & WebView Ownership

    /// Whether leaving `tab` (the outgoing tab or its Peek) puts its playing
    /// video into picture in picture: not when the tab is closing, nor on a
    /// site whose picture in picture switch is off (TASK-188).
    private func entersPictureInPictureOnLeaving(_ tab: BrowserTab) -> Bool {
        let host = tab.url?.host ?? ""
        // `selectedTab` resolves in the active space, so the outgoing tab (and
        // its Peek) is always under the active space's profile. On a space
        // switch it does not resolve at all and nothing enters PiP.
        let siteOverride = activeSpace?.profile.flatMap {
            SiteSettingsStore.shared.override(.pictureInPicture, forSite: host, profileID: $0.id)
        }
        return AutomaticPictureInPicture.shouldEnter(isPlayingAudio: tab.isPlayingAudio, isMuted: tab.isMuted,
                                                     leavesClosingTab: selectionLeavesClosingTab,
                                                     siteOverride: siteOverride)
    }

    func selectTab(id: UUID) {
        guard let tab = activeSpace?.displayableTab(id: id) else { return }
        navigationSwipeWillSelect(id: id)

        // Not the outgoing page: focusing it here would leave keys on it when
        // it stays parented for PiP. The incoming one gets focus at the end.
        let paletteWasShowing = commandPaletteView != nil
        dismissCommandPalette(restoringFocus: false)

        if let previousTab = selectedTab {
            // Enter PiP for peek before hidePeekUI() removes it from the hierarchy.
            if let peekTab = previousTab.peekTab, entersPictureInPictureOnLeaving(peekTab) {
                peekTab.enterPictureInPicture()
                pipContentView = peekTab.webView
            }
            // Before the Peek leaves the screen: it is pictured with its host.
            stampDeselected(previousTab)
            hidePeekUI()
            if entersPictureInPictureOnLeaving(previousTab) {
                previousTab.enterPictureInPicture()
                // Keep the container in the hierarchy so WebKit can capture the
                // video's on-screen frame for the PiP animation origin.
                pipContentView = previousTab.webViewContainer
            }
        } else {
            hidePeekUI()
        }
        removeContentViews()
        localSnapshot = nil

        selectedTabID = id
        activeSpace?.selectedTabID = id
        activeTabSubscriptions.removeAll()
        dragHandle.isHidden = false

        // A pinned split wakes BOTH sides: activate a dormant partner entry
        // (the pinned analog of the sleeping-member wake below) so the group
        // resolves to two live panes before hosting.
        if let space = activeSpace,
           let entry = space.pinnedEntries.first(where: { $0.tab?.id == id }),
           let groupID = entry.splitGroupID {
            for member in store.pinnedSplitEntries(groupID: groupID, in: space) where member.tab == nil {
                store.activatePinnedEntry(id: member.id, in: space)
            }
        }
        // Both panes of a split are on screen together: wake and un-stamp the
        // partner too, or it would sleep (or stay asleep) behind a live pane.
        let members = splitMembers(of: tab)
        for member in members {
            member.lastDeselectedAt = nil
            wakeIfNeeded(member)
        }
        if members.count == 2, let space = activeSpace,
           let groupID = store.splitGroup(containing: tab.id, in: space)?.groupID {
            lastFocusedSplitMember[groupID] = tab.id
        }

        bindSelectedTabChrome()

        if let space = activeSpace {
            tabSidebar.applyState(pinnedEntries: space.pinnedEntries, pinnedFolders: space.pinnedFolders,
                                  tabs: currentTabs, selectedTabID: id)
        }

        tabSidebar.suppressingSelectionCallbacks {
            if let index = activeSpace?.pinnedEntries.firstIndex(where: { $0.tab?.id == id }) {
                tabSidebar.selectedPinnedTabIndex = index
            } else if let index = currentTabs.firstIndex(where: { $0.id == id }) {
                tabSidebar.selectedTabIndex = index
            } else {
                // Favorite tabs aren't in the table — deselect any table row
                tabSidebar.tableView.deselectAll(nil)
            }
        }

        // Update favorite selection highlight
        tabSidebar.updateFavoriteSelection(selectedTabID: id)

        if window?.isKeyWindow == true || members.allSatisfy({ $0.webViewContainer?.superview == nil }) {
            claimWebView(for: tab)
        } else {
            showSnapshot(for: tab)
        }
        // On screen again: pictured when they leave next (TASK-325).
        dropOpenerUnderlays(for: members)

        tab.exitPictureInPicture()
        tab.peekTab?.exitPictureInPicture()
        // On screen again: a page the now-playing bar paused gets its media back.
        // (`selectedTabID`'s didSet schedules this window's bar update.)
        for member in members { member.nowPlayingTabWasSelected() }

        // Restore peek overlay if the incoming tab has one
        restorePeekOverlayIfNeeded()

        // Last, so a switch onto a tab with a saved peek announces the peek
        // once instead of host-then-peek: the restore's own announce (in
        // `presentPeekWebView`) has already fired with the correct handover and
        // this call dedupes to nothing. With no peek it is the single
        // announcement — and it still runs after the members are woken and
        // claimed, so a freshly woken tab is reported open before it is
        // reported active (TASK-51).
        announceExtensionActiveTabIfChanged()

        // Also when nothing holds keyboard focus — the selection at launch, or
        // a switch away from a page that had it (its web view just left the
        // window) — so the page takes keys without a click (TASK-128). Focus
        // held by a control, such as the find bar, stays; the sidebar's tab
        // list holds none, and hands it over after a click (TASK-174).
        if paletteWasShowing || isKeyboardFocusUnheld { restoreWebContentFocus() }
    }

    /// Whether keyboard focus is on nothing the user is looking at: the window
    /// itself, or the outgoing page while it stays parented for its PiP
    /// capture (`pipContentView`) — that one never left the window, so it would
    /// keep the keys, and drop them on the window when the hold ends.
    private var isKeyboardFocusUnheld: Bool {
        guard let window else { return false }
        if window.firstResponder === window { return true }
        guard let pipping = pipContentView, let responder = window.firstResponder as? NSView else { return false }
        return responder.isDescendant(of: pipping)
    }

    /// Marks the tab as having just left this window's screen — the timestamp
    /// `TabStore.sleepStaleTabs` measures idleness from (nil = selected
    /// somewhere). Every pane of a split is stamped: the unfocused pane has no
    /// selection of its own, and without a timestamp it would never go stale.
    /// Must run while the tab still resolves in `activeSpace`, so a space
    /// switch stamps before it moves `activeSpaceID`.
    private func stampDeselected(_ tab: BrowserTab) {
        let now = Date()
        for member in splitMembers(of: tab) {
            member.lastDeselectedAt = now
            // Leaving is also a visit for the Control+Tab switcher (TASK-108),
            // pictured while the pane is still on screen.
            captureSwitcherPreview(of: member)
            member.switcherPreviewAt = now
            // What shows under a back swipe that closes a tab it opened (TASK-325).
            captureOpenerUnderlayIfNeeded(of: member)
        }
        // The Peek over the tab is part of what its card shows (TASK-173).
        tab.peekTab.map(captureSwitcherPreview(of:))
    }

    /// The selected tab's split partners (both panes, visual order) — or just
    /// the tab itself when it isn't in a split group.
    func splitMembers(of tab: BrowserTab) -> [BrowserTab] {
        guard let space = activeSpace,
              let group = store.splitGroup(containing: tab.id, in: space) else { return [tab] }
        return group.members
    }

    /// Script message handlers this controller registers on every owned pane webview.
    private static let editableFieldFocusHandlerName = "editableFieldFocus"
    private static let ownedScriptHandlerNames = ["linkHover", editableFieldFocusHandlerName]

    /// Wake a sleeping split member alongside the focused pane, mirroring the
    /// wake path in `selectTab`. Guards on the missing webView rather than
    /// `isSleeping` so a tab that lost its webView without being flagged asleep
    /// is also rebuilt instead of hosting as an empty pane (`wake()` re-guards,
    /// so a live webView is never replaced). `wake()` itself reports the new
    /// web view open (TASK-52); this only re-announces the activation that
    /// `notifyExistingTabs` skipped while the tab slept.
    ///
    /// The activation is only for the focused pane: waking a split *partner*
    /// must not tell WebKit the unfocused pane is active (the tracker dedupes
    /// by identity, so it would never correct it — e.g. `windowDidBecomeKey` →
    /// `claimWebView` → `wakeIfNeeded(partner)` or `refreshSplitHostingIfNeeded`).
    /// For the focused pane it stays a direct announcement, not one through the
    /// tracker: a re-opened web view is re-announced regardless of whether the
    /// active tab changed (TASK-51).
    private func wakeIfNeeded(_ tab: BrowserTab) {
        guard tab.webView == nil else { return }
        tab.wake()
        guard tab === selectedTab, let profile = activeSpace?.profile else { return }
        ExtensionTabLifecycle.didActivate(tab, in: profile)
    }

    /// A hosted web view built from a profile's configuration runs extension
    /// content scripts, so the tab behind it must be one the contexts were told
    /// about — the placement rule in `ExtensionTabLifecycle` (TASK-52). Debug
    /// only: in release an unregistered tab merely loses `sender.tab`.
    private func assertExtensionRegistered(_ tab: BrowserTab, _ what: @autoclosure () -> String) {
        // The same predicate the placement rule uses: a controller whose profile
        // is gone is deliberately never reported, so it must not trip this.
        guard let controller = tab.webView?.configuration.webExtensionController,
              Profile.profile(owning: controller) != nil else { return }
        assert(tab.extensionRegisteredProfile != nil,
               "\(what()) hosts an extension-controller web view no context was told about (TASK-52)")
    }

    private func claimWebView(for tab: BrowserTab) {
        let members = splitMembers(of: tab)
        // Rebuild any missing webView before hosting — selectTab wakes members
        // itself, but the refreshSplitHostingIfNeeded path arrives here without
        // that pass.
        for member in members {
            wakeIfNeeded(member)
            assertExtensionRegistered(member, "the claimed pane \(member.id)")
        }
        if members.count == 2 {
            claimSplitWebViews(members: members, focused: tab)
        } else {
            claimSingleWebView(for: tab)
        }
        // Safety net: a claimed webview with no content — its load never
        // started, or its web content process died while unparented — hosts
        // as a dead white pane. Kick a load of the tab's last known URL. Not
        // `load(_:)`: this is nobody's request, and a restored session whose
        // kick fails offline must stay restored rather than get an error page
        // (TASK-45).
        for member in members {
            member.loadIfStalled()
        }
        refreshDevToolbars()
        // Whether each hosted pane gets Detour's own back swipe (TASK-325).
        refreshNavigationSwipeModes()
        bindNavigationSwipePanes()
    }

    private func wireOwnedWebView(_ webView: WKWebView) {
        webView.navigationDelegate = self
        webView.uiDelegate = self
        // WebKit's gesture on, and any own-swipe mode undone; the claim
        // applies the mode this window gives the tab (TASK-325).
        resetNavigationSwipeMode(of: webView)
        let ucc = webView.configuration.userContentController
        for name in Self.ownedScriptHandlerNames {
            ucc.removeScriptMessageHandler(forName: name)
            // Weakly: a handler left on a page this window no longer hosts must
            // not keep the window alive after it closes (TASK-315).
            ucc.add(WeakScriptMessageHandler(self), name: name)
        }
    }

    /// Detach this window's script message handlers from `webView`, which it
    /// stops hosting.
    private func releaseScriptHandlers(of webView: WKWebView) {
        let ucc = webView.configuration.userContentController
        for name in Self.ownedScriptHandlerNames {
            ucc.removeScriptMessageHandler(forName: name)
        }
        // `isEditingWebContent` is kept: the page keeps its DOM focus when
        // the tab is switched away or moves to another window, and no focusin
        // comes when it is shown again. Cleared here, Cmd+Z in a field still
        // focused after a tab switch ran the browser's undo (TASK-345). Undo
        // routing reads it only while the web view is first responder.
    }

    private func postOwnershipChanged(tabIDs: [UUID], focusedID: UUID, snapshot: NSImage?) {
        var userInfo: [String: Any] = ["tabID": focusedID, "tabIDs": tabIDs]
        if let snapshot {
            userInfo["snapshot"] = snapshot
        }
        NotificationCenter.default.post(
            name: .webViewOwnershipChanged,
            object: self,
            userInfo: userInfo
        )
    }

    // MARK: - Content-area split drop zone

    /// The tab a content-area edge drop would split with: the selected tab, only
    /// while it is an ungrouped normal tab (pinned/favorite backing tabs are not
    /// in space.tabs; grouped tabs reject — one split per tab).
    var splitDropTargetTabID: UUID? {
        guard let space = activeSpace, let id = selectedTabID,
              let tab = space.tabs.first(where: { $0.id == id }),
              tab.splitGroupID == nil else { return nil }
        return id
    }

    func installSplitDropZone() {
        guard splitDropZoneView == nil, splitDropTargetTabID != nil else { return }
        let zone = SplitDropZoneView(frame: contentContainerView.bounds)
        zone.autoresizingMask = [.width, .height]
        zone.payloadValidator = { [weak self] payload in
            guard let self else { return false }
            return validateContentSplitDrop(payload: payload, sidebarID: self.tabSidebar.sidebarID,
                                            activeSpaceID: self.activeSpaceID, targetTabID: self.splitDropTargetTabID)
        }
        zone.onDrop = { [weak self] payload, edge in
            // The payload was validated in the same stack (performDragOperation runs
            // payloadValidator first); what can have gone stale since the drag began
            // is the DRAGGED tab — another window sharing the space may have closed,
            // pinned, or split it. Re-resolve it like the sidebar's resolveDragSource
            // does, so acceptance feedback matches whether createSplit will act.
            guard let self, let space = self.activeSpace, let targetID = self.splitDropTargetTabID,
                  space.tabs.contains(where: { $0.id == payload.itemID && $0.splitGroupID == nil }) else { return false }
            self.tabSidebar.performContentAreaSplitDrop(draggedTabID: payload.itemID, targetTabID: targetID, edge: edge)
            return true
        }
        contentContainerView.addSubview(zone, positioned: .below, relativeTo: dragHandle)
        splitDropZoneView = zone
    }

    func removeSplitDropZone() {
        splitDropZoneView?.removeFromSuperview()
        splitDropZoneView = nil
    }

    private func claimSingleWebView(for tab: BrowserTab) {
        // A running separation veneer for this same tab keeps playing over
        // idempotent re-claims; any other veneer is stale once single hosting
        // takes over (a formation veneer's pair never equals [tab.id]).
        if splitRevealOverlay != nil, splitRevealOverlayMemberIDs != [tab.id] {
            removeSplitRevealOverlay()
        }
        guard let webView = tab.webView else { return }
        tab.ensureWebViewContainer()
        guard let container = tab.webViewContainer else { return }

        // Consume the one-shot BEFORE the teardown below, while both panes
        // are still on screen to snapshot.
        let separation = takeSplitSeparationContext(for: tab)

        // Already hosting this pane — just refresh. Not a show: the container
        // never left the window (nothing hides it; a covering window is the
        // occlusion handler's count), and this branch runs on every
        // `windowDidBecomeKey` — popovers closing, Cmd-Tab — so counting it
        // would spend the show budget on events that strand nothing (TASK-104).
        if container.superview === contentContainerView {
            container.isHidden = false
            container.frame = contentContainerView.bounds
            // The container may arrive here still pinned from the PiP capture
            // hold (a split pane re-selected within the cleanup delay).
            container.autoresizingMask = [.width, .height]
            // A page re-selected within that hold never left the window, but
            // `removeContentViews` took its handlers when it entered PiP
            // (TASK-315): give them back.
            if container === pipContentView {
                wireOwnedWebView(webView)
            }
            anchorLinkStatusBar(to: webView)
            return
        }
        // The pane is about to be attached to this window: a hidden -> visible
        // transition WebKit leaks surfaces on (TASK-104).
        tab.noteShown()

        // Snapshot what the previous owner displayed at its current size: the
        // whole split view when the pane was hosted in one (both panes, one
        // image), otherwise the container (webView + any docked inspector).
        let snapshotTarget = (container.superview as? NSSplitView) ?? container
        let priorSnapshot = snapshotWithinSuperview(of: snapshotTarget)

        removeContentViews()

        container.removeFromSuperview()
        resetSplitPaneChrome(container)
        wireOwnedWebView(webView)

        // Use frame-based layout (not constraints) for WKWebView — Auto Layout breaks Web Inspector.
        contentContainerView.addSubview(container, positioned: .below, relativeTo: dragHandle)
        container.frame = contentContainerView.bounds

        anchorLinkStatusBar(to: webView)

        postOwnershipChanged(tabIDs: [tab.id], focusedID: tab.id, snapshot: priorSnapshot)

        // The container was re-added above a still-playing same-tab veneer —
        // lift it back on top or the rest of the animation plays hidden.
        if let overlay = splitRevealOverlay {
            overlay.removeFromSuperview()
            contentContainerView.addSubview(overlay, positioned: .below, relativeTo: dragHandle)
        }

        if let separation {
            installSplitSeparationOverlay(separation, for: tab)
        }
    }

    /// Hosts both panes of the focused tab's split group in an NSSplitView.
    /// NSSplitView manages child frames directly (no Auto Layout inside), which
    /// preserves the frame-based-layout requirement that keeps the docked Web
    /// Inspector working.
    private func claimSplitWebViews(members: [BrowserTab], focused: BrowserTab) {
        // A running reveal for these same members keeps playing over the
        // idempotent re-claim; any other content change makes it stale.
        if splitRevealOverlay != nil, splitRevealOverlayMemberIDs != members.map(\.id) {
            removeSplitRevealOverlay()
        }
        // Consume the one-shot BEFORE the teardown below, while the pane the
        // user was looking at is still on screen to snapshot.
        let reveal = takeSplitRevealContext(members: members)

        for member in members {
            member.ensureWebViewContainer()
        }
        let containers = members.compactMap(\.webViewContainer)
        guard containers.count == 2, let focusedWebView = focused.webView else {
            claimSingleWebView(for: focused)
            return
        }
        // The stored fraction lives on the tabs for a normal split and on the
        // entries for a pinned split — the store helper reads either.
        let fraction = activeSpace.flatMap { store.splitFraction(containing: members[0].id, in: $0) } ?? 0.5

        // Already hosting exactly these panes — just refresh. Not a show, for
        // the same reason as the refresh branch of `claimSingleWebView`.
        if hostedSplitMatches(members), let split = hostedSplitView {
            split.isHidden = false
            split.frame = hostedSplitFrame
            applySplitFraction(fraction, to: split)
            updateSplitPaneFocus()
            anchorLinkStatusBar(to: focusedWebView)
            return
        }
        // Both panes are about to be attached, so both are shown (TASK-104).
        for member in members { member.noteShown() }

        // Snapshot what the previous owner displayed (see claimSingleWebView).
        let snapshotTarget = containers.compactMap { $0.superview as? NSSplitView }.first
            ?? containers.first { $0.superview != nil }
        let priorSnapshot = snapshotTarget.flatMap { snapshotWithinSuperview(of: $0) }

        removeContentViews()

        for member in members {
            member.webViewContainer?.removeFromSuperview()
            if let webView = member.webView {
                wireOwnedWebView(webView)
            }
        }

        let split = HostedSplitView()
        split.isVertical = true
        split.delegate = self
        split.onEffectiveAppearanceChange = { [weak self] in self?.updateSplitPaneFocus() }
        split.translatesAutoresizingMaskIntoConstraints = true
        split.autoresizingMask = [.width, .height]
        split.frame = hostedSplitFrame
        for container in containers {
            container.isHidden = false
            split.addArrangedSubview(container)
        }
        contentContainerView.addSubview(split, positioned: .below, relativeTo: dragHandle)
        hostedSplitView = split
        applySplitFraction(fraction, to: split)
        updateSplitPaneFocus()

        anchorLinkStatusBar(to: focusedWebView)

        postOwnershipChanged(tabIDs: members.map(\.id), focusedID: focused.id, snapshot: priorSnapshot)

        // A same-members re-claim (a left-edge drop's selection restore lands
        // on the dragged member → selectTab → full rebuild) re-adds the split
        // as the highest content subview, covering a still-playing veneer —
        // lift it back on top or the rest of the animation plays hidden.
        if let overlay = splitRevealOverlay {
            overlay.removeFromSuperview()
            contentContainerView.addSubview(overlay, positioned: .below, relativeTo: dragHandle)
        }

        if let reveal {
            installSplitRevealOverlay(reveal, split: split, members: members)
        }
    }

    private func applySplitFraction(_ fraction: Double, to split: NSSplitView) {
        let available = split.bounds.width - split.dividerThickness
        guard available > 0 else {
            pendingSplitFraction = fraction
            return
        }
        pendingSplitFraction = nil
        isApplyingSplitLayout = true
        // Tile both panes explicitly before setPosition. setPosition resizes
        // the divider's neighbors from their CURRENT frames, preserving far
        // edges — a container carrying a stale frame from an earlier hosting
        // (e.g. it was the left pane before the group re-formed with it on
        // the right) collapses to zero width and shows as a dead white half,
        // and nothing retiles it until the window resizes.
        let rects = splitPaneRects(in: split.bounds, inset: 0,
                                   gap: split.dividerThickness, fraction: fraction)
        let panes = split.arrangedSubviews
        if panes.count == 2 {
            panes[0].frame = rects.left
            panes[1].frame = rects.right
        }
        split.setPosition(rects.left.width, ofDividerAt: 0)
        split.layoutSubtreeIfNeeded()
        isApplyingSplitLayout = false
    }

    /// Runs a pending debounced divider-fraction write immediately instead of
    /// dropping it — content teardown inside the debounce window (tab switch,
    /// ownership handoff) must not lose the user's divider position.
    private func flushPendingSplitFractionCommit() {
        guard let commit = splitFractionCommit else { return }
        splitFractionCommit = nil
        commit.perform()
        commit.cancel()
    }

    /// Fullscreen drops the card look: a gutter and rounded corners against
    /// the bare screen edge waste space without the window chrome that
    /// motivated them, so the panes go full bleed and square.
    private var hostedSplitIsFullBleed: Bool {
        window?.styleMask.contains(.fullScreen) == true
    }

    private var hostedSplitCornerRadius: CGFloat {
        hostedSplitIsFullBleed ? 0 : UIConstants.splitPaneCornerRadius
    }

    /// The hosted split's frame: inset from the content area so the panes read
    /// as rounded cards (matching the drop-zone previews) instead of running
    /// into the window edges. Full bleed in fullscreen.
    private var hostedSplitFrame: NSRect {
        let inset = hostedSplitIsFullBleed ? 0 : UIConstants.splitPaneInset
        return contentContainerView.bounds.insetBy(dx: inset, dy: inset)
    }

    // MARK: - Split formation reveal

    /// What the formation animation needs from the moment before the claim
    /// tears the single hosting down: which pane the user was already looking
    /// at, and its full-bleed pixels.
    private struct SplitRevealContext {
        let existingIndex: Int
        let snapshot: NSImage?
    }

    /// Consumes the one-shot `animateNextSplitClaim`. Returns a context only
    /// for the transition the user actually watched: this window hosting one
    /// of `members` full-bleed (not a snapshot stand-in, not already a split).
    private func takeSplitRevealContext(members: [BrowserTab]) -> SplitRevealContext? {
        guard animateNextSplitClaim else { return nil }
        animateNextSplitClaim = false
        guard hostedSplitView == nil,
              contentContainerView.bounds.width > 0,
              let index = members.firstIndex(where: { $0.webViewContainer?.superview === contentContainerView }),
              let container = members[index].webViewContainer
        else { return nil }
        return SplitRevealContext(existingIndex: index, snapshot: snapshotImage(of: container))
    }

    /// What the separation animation needs from the moment before the claim
    /// tears the split down: both panes' pixels and frames, and which pane
    /// continues as the full-bleed single hosting.
    private struct SplitSeparationContext {
        let continuingIndex: Int
        let paneFrames: [NSRect]
        let paneSnapshots: [NSImage?]
    }

    /// Consumes the one-shot `animateNextSplitSeparation`. Returns a context
    /// only for the transition the user actually watched: this window hosting
    /// `tab` as one pane of the split that just dissolved.
    private func takeSplitSeparationContext(for tab: BrowserTab) -> SplitSeparationContext? {
        guard animateNextSplitSeparation else { return nil }
        animateNextSplitSeparation = false
        guard let split = hostedSplitView, split.superview === contentContainerView,
              contentContainerView.bounds.width > 0 else { return nil }
        let panes = split.arrangedSubviews
        guard panes.count == 2,
              let index = panes.firstIndex(where: { $0 === tab.webViewContainer })
        else { return nil }
        let frames = panes.map { split.convert($0.frame, to: contentContainerView) }
        // Snapshot each pane's web view, not the container: the focused
        // container's layer carries the focus border, which would bake into
        // the continuing card and stretch during the expand.
        let snapshots = panes.map { pane in
            webViews(in: pane).first.flatMap { snapshotImage(of: $0) } ?? snapshotImage(of: pane)
        }
        return SplitSeparationContext(continuingIndex: index, paneFrames: frames,
                                      paneSnapshots: snapshots)
    }

    /// Plays the formation animation over the freshly installed (already
    /// final) split: a card with the pre-drop content shrinks from full bleed
    /// into its pane while the incoming pane's card slides in from its edge,
    /// then the veneer fades to reveal the live panes. Purely cosmetic — the
    /// re-claims that follow a split drop (deferred sidebar selection restore
    /// → selectTab) rebuild identical content beneath it, so it never has to
    /// survive state it didn't expect.
    private func installSplitRevealOverlay(_ reveal: SplitRevealContext, split: NSSplitView,
                                           members: [BrowserTab]) {
        removeSplitRevealOverlay()
        let panes = split.arrangedSubviews
        guard panes.count == 2 else { return }
        let finalFrames = panes.map { split.convert($0.frame, to: contentContainerView) }
        let incomingIndex = 1 - reveal.existingIndex

        let overlay = makeSplitVeneerOverlay()

        let existingCard = makeSplitRevealCard(snapshot: reveal.snapshot)
        existingCard.frame = contentContainerView.bounds
        existingCard.layer?.cornerRadius = 0

        // The incoming pane may never have rendered (fresh wake) — its card
        // falls back to the window background and the live pane appears at
        // the fade.
        let incomingCard = makeSplitRevealCard(
            snapshot: members[incomingIndex].webView.flatMap { snapshotImage(of: $0) })
        let incomingFinal = finalFrames[incomingIndex]
        incomingCard.frame = offscreenPaneFrame(for: incomingFinal, paneIndex: incomingIndex)

        overlay.addSubview(existingCard)
        overlay.addSubview(incomingCard)
        beginSplitVeneer(overlay, memberIDs: members.map(\.id)) {
            existingCard.animator().frame = finalFrames[reveal.existingIndex]
            existingCard.layer?.cornerRadius = self.hostedSplitCornerRadius
            incomingCard.animator().frame = incomingFinal
        }
    }

    /// Shared veneer scaffold, part 1: the click-through overlay both
    /// installers decorate. Cards travel beyond the content area's edge, so
    /// without clipping a left-edge start/exit would draw over the sidebar.
    private func makeSplitVeneerOverlay() -> ClickThroughView {
        let overlay = ClickThroughView(frame: contentContainerView.bounds)
        overlay.autoresizingMask = [.width, .height]
        overlay.clipsToBounds = true
        return overlay
    }

    /// Shared veneer scaffold, part 2: installs the overlay below the drag
    /// handle, records its identity, and runs phase 1 (the 0.22s ease-out both
    /// directions time-mirror) into the shared fade.
    private func beginSplitVeneer(_ overlay: NSView, memberIDs: [UUID],
                                  animations: () -> Void) {
        contentContainerView.addSubview(overlay, positioned: .below, relativeTo: dragHandle)
        splitRevealOverlay = overlay
        splitRevealOverlayMemberIDs = memberIDs
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            ctx.allowsImplicitAnimation = true
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            animations()
        }, onMain: { [weak self, weak overlay] in
            guard let self, let overlay else { return }
            self.fadeOutSplitRevealOverlay(overlay)
        })
    }

    /// The offscreen rect a pane card slides in from (formation) or out to
    /// (separation) at its own edge: left pane beyond the left edge, right
    /// pane beyond the right.
    private func offscreenPaneFrame(for frame: NSRect, paneIndex: Int) -> NSRect {
        NSRect(x: paneIndex == 0 ? contentContainerView.bounds.minX - frame.width
                                 : contentContainerView.bounds.maxX,
               y: frame.minY, width: frame.width, height: frame.height)
    }

    /// Plays the separation animation over the freshly installed (already
    /// final) single hosting: the continuing pane's card expands from its
    /// pane frame to full bleed while the departing pane's card slides out
    /// toward its own edge, then the veneer fades to the live view. Exact
    /// time-mirror of `installSplitRevealOverlay`.
    private func installSplitSeparationOverlay(_ separation: SplitSeparationContext,
                                               for tab: BrowserTab) {
        removeSplitRevealOverlay()
        let departingIndex = 1 - separation.continuingIndex

        let overlay = makeSplitVeneerOverlay()
        // Unlike formation (whose frame-0 card is full bleed), two pane-sized
        // cards leave the gutters and divider gap uncovered — the live
        // full-bleed page would peek through. Back the veneer with what the
        // user saw there: the window background.
        overlay.wantsLayer = true
        overlay.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor

        let continuingCard = makeSplitRevealCard(
            snapshot: separation.paneSnapshots[separation.continuingIndex])
        continuingCard.frame = separation.paneFrames[separation.continuingIndex]

        let departingCard = makeSplitRevealCard(snapshot: separation.paneSnapshots[departingIndex])
        let departingStart = separation.paneFrames[departingIndex]
        departingCard.frame = departingStart
        let departingEnd = offscreenPaneFrame(for: departingStart, paneIndex: departingIndex)

        // Departing above continuing: the exit card slides out OVER the
        // expanding card, mirroring the incoming card arriving on top.
        overlay.addSubview(continuingCard)
        overlay.addSubview(departingCard)
        beginSplitVeneer(overlay, memberIDs: [tab.id]) {
            continuingCard.animator().frame = contentContainerView.bounds
            continuingCard.layer?.cornerRadius = 0
            departingCard.animator().frame = departingEnd
        }
    }

    /// Phase 2 of either veneer: fade to the live content beneath, then
    /// remove. Identity-guarded so a newer overlay is never clobbered.
    private func fadeOutSplitRevealOverlay(_ overlay: NSView) {
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.12
            overlay.animator().alphaValue = 0
        }, onMain: { [weak self, weak overlay] in
            guard let overlay else { return }
            overlay.removeFromSuperview()
            if let self, self.splitRevealOverlay === overlay {
                self.splitRevealOverlay = nil
                self.splitRevealOverlayMemberIDs = []
            }
        })
    }

    private func removeSplitRevealOverlay() {
        splitRevealOverlay?.removeFromSuperview()
        splitRevealOverlay = nil
        splitRevealOverlayMemberIDs = []
    }

    /// A pane stand-in for the reveal veneer: a rounded card showing a static
    /// snapshot anchored at its top-left (cropping, not squishing, as the card
    /// resizes — the closest match to how live web content reflows) over the
    /// window background color.
    private func makeSplitRevealCard(snapshot: NSImage?) -> NSView {
        let card = NSView()
        card.wantsLayer = true
        guard let layer = card.layer else { return card }
        layer.masksToBounds = true
        layer.cornerRadius = hostedSplitCornerRadius
        layer.cornerCurve = .continuous
        layer.backgroundColor = NSColor.windowBackgroundColor.cgColor
        if let snapshot {
            var rect = NSRect(origin: .zero, size: snapshot.size)
            if let cgImage = snapshot.cgImage(forProposedRect: &rect, context: nil, hints: nil) {
                layer.contents = cgImage
                layer.contentsGravity = .topLeft
                layer.contentsScale = window?.backingScaleFactor ?? 2
            }
        }
        return card
    }

    /// Pane chrome for a hosted split: each pane is a rounded, shadowed card,
    /// the focused one marked by a hairline border. The shadow requires the
    /// pane layer NOT to clip (masksToBounds kills the shadow), so content is
    /// clipped one level down by WebViewContainerView, which also covers
    /// subviews WebKit attaches later (the docked inspector).
    private func updateSplitPaneFocus() {
        guard let split = hostedSplitView else { return }
        let focusedContainer = selectedTab?.webViewContainer
        // Resolve the dynamic border color under the split's own appearance;
        // HostedSplitView re-runs this pass when that appearance changes.
        var focusBorderColor: CGColor?
        split.effectiveAppearance.performAsCurrentDrawingAppearance {
            focusBorderColor = UIConstants.splitPaneFocusBorderColor.cgColor
        }
        let radius = hostedSplitCornerRadius
        for pane in split.arrangedSubviews {
            pane.wantsLayer = true
            let isFocused = pane === focusedContainer
            pane.layer?.borderWidth = isFocused ? 2 : 0
            pane.layer?.borderColor = isFocused ? focusBorderColor : nil
            pane.layer?.cornerRadius = radius
            pane.layer?.cornerCurve = .continuous
            pane.layer?.masksToBounds = false
            pane.layer?.shadowColor = NSColor.black.cgColor
            pane.layer?.shadowOpacity = hostedSplitIsFullBleed ? 0 : UIConstants.splitPaneShadowOpacity
            pane.layer?.shadowRadius = UIConstants.splitPaneShadowRadius
            pane.layer?.shadowOffset = UIConstants.splitPaneShadowOffset
            (pane as? WebViewContainerView)?.contentCornerRadius = radius
        }
        updateSplitPaneShadowPaths()
    }

    /// Keeps each pane's shadow shape in sync with its frame: shadowPath does
    /// not track bounds changes, and without an explicit path CA re-derives
    /// the shadow from the composited web content on every frame.
    private func updateSplitPaneShadowPaths() {
        guard let split = hostedSplitView else { return }
        let radius = hostedSplitCornerRadius
        for pane in split.arrangedSubviews {
            pane.layer?.shadowPath = CGPath(roundedRect: pane.bounds,
                                            cornerWidth: radius,
                                            cornerHeight: radius,
                                            transform: nil)
        }
    }

    /// Strips split-pane chrome from a container returning to full-bleed
    /// single hosting, where a leftover radius or shadow would show against
    /// the window edges. Also restores the autoresizing mask: NSSplitView's
    /// tiling overwrites pane masks (repurposing them as divider-relative
    /// springs), and a container re-hosted with that leftover mask keeps a
    /// fixed size instead of tracking window resizes.
    private func resetSplitPaneChrome(_ pane: NSView) {
        pane.layer?.borderWidth = 0
        pane.layer?.cornerRadius = 0
        pane.layer?.shadowOpacity = 0
        pane.layer?.shadowPath = nil
        (pane as? WebViewContainerView)?.contentCornerRadius = 0
        pane.autoresizingMask = [.width, .height]
    }

    /// Whether the hosted split view is parented in this window's content area
    /// and shows exactly `members`' containers, in order. The single source of
    /// truth for "already hosting these panes" — claim and refresh both use it.
    private func hostedSplitMatches(_ members: [BrowserTab]) -> Bool {
        guard let split = hostedSplitView, split.superview === contentContainerView else { return false }
        let containers = members.compactMap(\.webViewContainer)
        return containers.count == members.count && split.arrangedSubviews == containers
    }

    /// Re-claims content after a structural split change that didn't go through
    /// `selectTab` — a pane closed out from under the split, Separate Tabs, or a
    /// split formed around the selected tab (context menu) — so the hosted view
    /// (single container vs split view) matches the selected tab's group state.
    func refreshSplitHostingIfNeeded() {
        // A split made or broken around the selection changes which panes are visible.
        scheduleNowPlayingUpdate()
        guard let tab = selectedTab, ownsWebView else { return }
        let members = splitMembers(of: tab)
        let hostingSplit = hostedSplitView?.superview === contentContainerView
        let matches = members.count == 2 ? hostedSplitMatches(members) : !hostingSplit
        guard !matches else { return }
        claimWebView(for: tab)
    }

    func snapshotImage(of view: NSView) -> NSImage? {
        guard view.bounds.width > 0, view.bounds.height > 0,
              let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            return nil
        }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        let image = NSImage(size: view.bounds.size)
        image.addRepresentation(bitmap)
        return image
    }

    /// Snapshot of `view` composed at its frame within its superview's bounds.
    /// A hosted split is inset from the content area; snapshotting just the
    /// split and displaying it full-bleed would shift and rescale the stand-in
    /// relative to what was live. Composing keeps the gutters, so the image
    /// maps 1:1 onto the content area. Full-bleed views pass through unchanged.
    private func snapshotWithinSuperview(of view: NSView) -> NSImage? {
        guard let image = snapshotImage(of: view) else { return nil }
        guard let superview = view.superview, view.frame != superview.bounds,
              superview.bounds.width > 0, superview.bounds.height > 0 else { return image }
        let frame = view.frame
        return NSImage(size: superview.bounds.size, flipped: false) { _ in
            image.draw(in: frame)
            return true
        }
    }

    private func showSnapshot(for tab: BrowserTab) {
        removeSplitRevealOverlay()
        removeContentViews()

        let imageView = NSImageView()
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.alphaValue = 0.5
        imageView.translatesAutoresizingMaskIntoConstraints = false
        contentContainerView.addSubview(imageView, positioned: .below, relativeTo: dragHandle)

        webViewTopConstraint = imageView.topAnchor.constraint(equalTo: contentContainerView.topAnchor)
        NSLayoutConstraint.activate([
            webViewTopConstraint!,
            imageView.bottomAnchor.constraint(equalTo: contentContainerView.bottomAnchor),
            imageView.leadingAnchor.constraint(equalTo: contentContainerView.leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: contentContainerView.trailingAnchor),
        ])
        snapshotImageView = imageView

        // Prefer the snapshot handed over when another window took ownership;
        // otherwise render the tab's live web view (it's a shared instance, even
        // if currently parented in another window) so we don't show an empty
        // dimmed pane. Falls back to nil (empty) only for sleeping tabs.
        imageView.image = localSnapshot ?? liveSnapshot(for: tab)
    }

    /// Renders the tab's live content wherever it is currently parented: the
    /// whole split view when the tab's group is hosted in another window (both
    /// panes in one image), else the tab's own webview.
    private func liveSnapshot(for tab: BrowserTab) -> NSImage? {
        let members = splitMembers(of: tab)
        if members.count == 2,
           let split = members[0].webViewContainer?.superview as? NSSplitView {
            return snapshotWithinSuperview(of: split)
        }
        // A dev-mode page is pictured with its toolbar, as the handoff
        // snapshot (of the container) shows it; the bare web view would be
        // shorter than the content area and sit offset in the stand-in.
        if let container = tab.webViewContainer, container.isShowingDevToolbar {
            return snapshotImage(of: container)
        }
        return tab.webView.flatMap { snapshotImage(of: $0) }
    }

    private func removeContentViews() {
        isShowingEmptyState = false
        // A swipe being tracked ends with the content it was over; a finished
        // one's veneer stays for its fade over the result (TASK-325).
        cancelNavigationSwipe(reason: "content replaced")
        // Reparent before the container teardown below removes its subtree.
        if linkStatusBar.superview !== contentContainerView {
            anchorLinkStatusBar(to: contentContainerView)
        }
        flushPendingSplitFractionCommit()
        let currentPeekWebView = selectedTab?.peekTab?.webView
        // The page entering picture in picture stays parented for WebKit's
        // animation (the loop below skips it), but this window stops hosting
        // it now: its handlers go like any other outgoing page's (TASK-315).
        // Only while it is still here: within the hold another window may
        // have claimed the container, and the handlers are then that window's.
        if let pipping = pipContentView, pipping.isDescendant(of: contentContainerView) {
            webViews(in: pipping).forEach(releaseScriptHandlers(of:))
            webViews(in: pipping).forEach(resetNavigationSwipeMode(of:))
        }
        // The split-reveal veneer is NOT removed here: the claim that follows a
        // split drop re-runs within a tick (deferred sidebar selection restore
        // → selectTab) and must not cut the animation short. The claim paths
        // remove it themselves when hosting moves to different content.
        for subview in contentContainerView.subviews where subview !== findBar && subview !== dragHandle && subview !== peekOverlayView && subview !== currentPeekWebView && subview !== linkStatusBar && subview !== emptyStateLabel && subview !== pipContentView && subview !== splitDropZoneView && subview !== splitRevealOverlay && subview !== automationIndicator && subview !== navigationSwipe.finishingOverlay {
            webViews(in: subview).forEach(releaseScriptHandlers(of:))
            // The own swipe exists only while a window hosts the view (TASK-325).
            webViews(in: subview).forEach(resetNavigationSwipeMode(of:))
            // Dismantle a split view before removing it so pane containers end
            // up superview-less, like a single tab's container after handoff —
            // downstream checks treat "has a superview" as "hosted somewhere".
            // The pane entering PiP is instead kept parented as a direct
            // subview (mirroring the single-tab path) so WebKit can capture
            // the animation origin; the delayed cleanup below removes it.
            if subview === hostedSplitView, let split = subview as? NSSplitView {
                for pane in split.arrangedSubviews {
                    let frameInContent = split.convert(pane.frame, to: contentContainerView)
                    pane.removeFromSuperview()
                    resetSplitPaneChrome(pane)
                    if pane === pipContentView {
                        pane.frame = frameInContent
                        // Pin the pane for the capture hold: the resize-tracking
                        // mask restored above would stretch it away from the
                        // captured video frame if the window resized within the
                        // delay. The next claim restores the mask.
                        pane.autoresizingMask = []
                        contentContainerView.addSubview(pane, positioned: .below, relativeTo: dragHandle)
                    }
                }
                hostedSplitView = nil
                pendingSplitFraction = nil
            }
            subview.removeFromSuperview()
        }
        snapshotImageView = nil
        webViewTopConstraint = nil
        linkStatusBar.hide()
        devToolbarSubscriptions.removeAll()
        updateFindBarPlacement()

        // Clean up the PiP content view after WebKit has captured the animation origin.
        if let pipping = pipContentView {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self else { return }
                // If the tab was re-selected within the delay, its container is
                // now the active owned content — don't rip it out; just drop
                // the stale PiP reference. Descendant, not direct-subview: a
                // re-selected split pane lives inside the hosted split view.
                if pipping === self.selectedTab?.webViewContainer, pipping.isDescendant(of: self.contentContainerView) {
                    if self.pipContentView === pipping { self.pipContentView = nil }
                    return
                }
                pipping.removeFromSuperview()
                if self.pipContentView === pipping { self.pipContentView = nil }
            }
        }
    }

    /// Returns the tab WKWebViews under a direct subview of `contentContainerView`.
    /// Subviews may be raw webviews (peek, PiP), a `BrowserTab.webViewContainer`
    /// wrapping the tab's webview, or a hosted split view holding two such
    /// containers. Deliberately shallow — never recurses into webview or
    /// inspector internals.
    private func webViews(in subview: NSView) -> [WKWebView] {
        if let webView = subview as? WKWebView { return [webView] }
        if let split = subview as? NSSplitView {
            return split.arrangedSubviews.compactMap(pageWebView(in:))
        }
        return pageWebView(in: subview).map { [$0] } ?? []
    }

    /// The page in a tab's container: its hosted web view, not just the first
    /// WKWebView child. A docked Web Inspector's frontend (a
    /// `WKInspectorWKWebView`) sits in the same container *before* the page,
    /// so the first child would be the inspector (TASK-315). Nil when the page
    /// has left the container: its handlers are then another host's.
    private func pageWebView(in container: NSView) -> WKWebView? {
        guard let hosted = (container as? WebViewContainerView)?.hostedWebView as? WKWebView,
              hosted.superview === container else { return nil }
        return hosted
    }

    /// Rebinds all selected-tab chrome (display bindings + window title) to the
    /// current `selectedTab`. Split pane-focus changes call this without
    /// re-running the content-view swap — both panes are already hosted.
    private func bindSelectedTabChrome() {
        activeTabSubscriptions.removeAll()
        bindDisplayTab()
        guard let tab = selectedTab else { return }
        tab.$title
            .receive(on: RunLoop.main)
            .sink { [weak self] title in
                self?.window?.title = title
            }
            .store(in: &activeTabSubscriptions)
    }

    /// A pane webview became first responder: move pane focus to its member.
    /// The address bar, nav buttons, find bar, and extensions all key off
    /// `selectedTabID`, which always identifies a specific member, so this is
    /// a chrome rebind only.
    func browserWebViewDidBecomeFirstResponder(_ webView: BrowserWebView) {
        // While a peek is open it owns the interaction (the overlay is modal);
        // retargeting selection out from under it would strand the outgoing
        // pane's overlay — mouse paths can't get here, but keyboard key-view
        // cycling can.
        guard peekOverlayView == nil,
              hostedSplitView != nil,
              let current = selectedTab,
              let space = activeSpace,
              let group = store.splitGroup(containing: current.id, in: space),
              let member = group.members.first(where: { $0.webView === webView }),
              member.id != selectedTabID else { return }

        selectedTabID = member.id
        activeSpace?.selectedTabID = member.id
        lastFocusedSplitMember[group.groupID] = member.id

        bindSelectedTabChrome()
        anchorLinkStatusBar(to: webView)
        updateSplitPaneFocus()

        // Same sidebar row stays selected; retarget its representative member
        // so the row shows the focused pane's title. A pinned split member
        // isn't in currentTabs (pinTab removes the backing tab from space.tabs),
        // so update the pinned selection instead — mirroring the selectTab path.
        if let index = currentTabs.firstIndex(where: { $0.id == member.id }) {
            tabSidebar.suppressingSelectionCallbacks {
                tabSidebar.selectedTabIndex = index
            }
        } else if let pinnedIndex = activeSpace?.pinnedEntries.firstIndex(where: { $0.tab?.id == member.id }) {
            tabSidebar.suppressingSelectionCallbacks {
                tabSidebar.selectedPinnedTabIndex = pinnedIndex
            }
        }
        reloadSelectedTabSidebarCell()

        // Pane focus is an activation as far as extensions are concerned (TASK-51).
        announceExtensionActiveTabIfChanged()

        // A saved peek on this pane stays dormant while the pane is unfocused;
        // focusing it restores the peek, matching tab-switch behavior.
        restorePeekOverlayIfNeeded()
    }

    private func bindDisplayTab() {
        displayTabSubscriptions.removeAll()
        guard let tab = displayTab else { return }

        tab.$url
            .receive(on: RunLoop.main)
            .sink { [weak self] url in
                self?.tabSidebar.fauxAddressBar.displayText = tab.displayHost
                // An internal page is served by Detour itself, so it gets the
                // lock as much as an https page does (TASK-86). A local file
                // has no connection to warn about (TASK-421).
                self?.tabSidebar.fauxAddressBar.isSecure =
                    url?.scheme == "https" || url == nil || InternalPage.isInternal(url) || LocalFile.isFileURL(url)
                self?.tabSidebar.reloadButton.isEnabled = url != nil
            }
            .store(in: &displayTabSubscriptions)

        tab.$isLoading
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] isLoading in
                self?.tabSidebar.updateReloadButton(isLoading: isLoading)
            }
            .store(in: &displayTabSubscriptions)

        // Delivered on a later turn of the run loop, so the tab's value is set
        // by then. The opener half is refreshed by the store (TASK-377).
        tab.$canGoBack
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshBackButton() }
            .store(in: &displayTabSubscriptions)

        tab.$canGoForward
            .receive(on: RunLoop.main)
            .sink { [weak self] canGoForward in
                self?.tabSidebar.forwardButton.isEnabled = canGoForward
            }
            .store(in: &displayTabSubscriptions)
    }

    // MARK: - Window Events

    @objc private func handleWebViewOwnershipChanged(_ notification: Notification) {
        guard let sender = notification.object as? BrowserWindowController, sender !== self else { return }
        let claimedIDs = notification.userInfo?["tabIDs"] as? [UUID]
            ?? (notification.userInfo?["tabID"] as? UUID).map { [$0] } ?? []
        // Whether or not this window shows the tab now (TASK-376).
        handOverForwardPictures(of: claimedIDs, to: sender)
        guard let tab = selectedTab else { return }
        // Another window claiming any pane of our selected tab's group takes
        // the whole hosted view with it — two windows showing the same split
        // may focus different members, so match on group membership, not the
        // single focused tabID.
        guard !Set(splitMembers(of: tab).map(\.id)).isDisjoint(with: claimedIDs) else { return }

        // The sender has already reparented the container by the time this
        // notification arrives, so `ownsWebView` is already false here. "We
        // were the owner" ⟺ we were displaying live content, not a snapshot.
        if snapshotImageView == nil {
            // Hide peek UI before losing ownership
            hidePeekUI()

            if let image = notification.userInfo?["snapshot"] as? NSImage {
                localSnapshot = image
            }
            showSnapshot(for: tab)
        }
        // The web view that left may have been the first responder. AppKit
        // resets that when a view leaves its window; never leave a responder
        // that now lives in the other window (TASK-135).
        if let window, let responder = window.firstResponder as? NSView, responder.window !== window {
            window.makeFirstResponder(nil)
        }
    }

    @objc private func handleExtensionTabShouldSelect(_ notification: Notification) {
        guard let info = notification.userInfo,
              let tabID = info["tabID"] as? UUID,
              let spaceID = info["spaceID"] as? UUID else { return }
        // Only handle if this window owns the space
        guard activeSpaceID == spaceID else { return }
        selectTab(id: tabID)
    }

    // MARK: - Navigation

    func ensureOwnsWebView() {
        if !ownsWebView, let tab = selectedTab {
            claimWebView(for: tab)
            focusWebContentIfUnheld()
        }
    }

    /// After this window took a web view over from another one — or became key
    /// with its own — the page gets the keyboard when nothing in the window
    /// holds it (TASK-135). The window lost its first responder when the web
    /// view left for the other window, and `claimWebView` only re-hosts; without
    /// this the page takes no keys until it is clicked. Focus held by a control
    /// (the sidebar, the palette, the find bar) stays where it is: the same rule
    /// as after a tab switch (TASK-128).
    private func focusWebContentIfUnheld() {
        if isKeyboardFocusUnheld { restoreWebContentFocus() }
    }


    func navigateToAddress(_ input: String) {
        guard selectedTab != nil else { return }
        let trimmed = input.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }

        ensureOwnsWebView()

        if let url = urlFromInput(trimmed) {
            selectedTab?.load(url)
        }
    }

    /// A URL the input denotes directly (explicit scheme or host-like); nil when
    /// the input is a search phrase. See `AddressInputClassifier`.
    func directURL(from input: String) -> URL? {
        AddressInputClassifier.directURL(from: input)
    }

    func urlFromInput(_ input: String) -> URL? {
        if let url = directURL(from: input) { return url }
        let engine = activeSpace?.profile?.searchEngine ?? .google
        return engine.searchURL(for: input)
    }

    // MARK: - Actions

    @objc func showWebInspector(_ sender: Any?) {
        guard let webView = selectedTab?.webView else { return }
        guard let inspector = webView.value(forKey: "_inspector") as? NSObject else { return }
        inspector.perform(Selector(("show")))
    }

    /// Cmd+Y: the History page, in the window's active space — so it sees that
    /// space's profile and nothing else (TASK-86).
    ///
    /// A second Cmd+Y selects the History tab the space already has rather than
    /// piling up identical ones; a pinned one counts, since pinning is where a
    /// page the user keeps around ends up. No active space (no window, or a
    /// window mid-teardown) is simply a no-op.
    @objc func showHistory(_ sender: Any?) {
        guard let space = activeSpace else { return }
        let candidates = space.tabs + space.pinnedEntries.compactMap(\.tab)
        if let existing = candidates.first(where: { $0.url.flatMap(InternalPage.init(url:)) == .history }) {
            selectTab(id: existing.id)
            return
        }
        let tab = store.addTab(in: space, internalPage: .history)
        selectTab(id: tab.id)
    }

    @objc func copyCurrentURL(_ sender: Any?) {
        copyURL(displayTab?.url)
    }

    /// Copy URL for the address bar's link button and the menu: the address
    /// without its tracking parameters (TASK-326); the tab keeps its own. A
    /// dev toolbar's link button copies its own pane's address as loaded
    /// (`asLoaded`, the user's decision on TASK-326), so a developer testing
    /// how their site handles `utm_*` gets the exact address.
    func copyURL(_ url: URL?, asLoaded: Bool = false) {
        guard let url else { return }
        let urlString = asLoaded ? url.absoluteString : TrackingParameters.copyableString(for: url)
        urlPasteboard.clearContents()
        urlPasteboard.setString(urlString, forType: .string)
        toastManager.show(message: "URL copied")
    }

    @objc func reloadPage(_ sender: Any?) {
        if let peek = selectedTab?.peekTab {
            peek.webView?.reload()
            return
        }
        ensureOwnsWebView()
        selectedTab?.reload()
    }

    @objc func zoomIn(_ sender: Any?) {
        guard let webView = selectedTab?.webView else { return }
        webView.pageZoom = min(webView.pageZoom + 0.1, 3.0)
    }

    @objc func zoomOut(_ sender: Any?) {
        guard let webView = selectedTab?.webView else { return }
        webView.pageZoom = max(webView.pageZoom - 0.1, 0.3)
    }

    @objc func zoomActualSize(_ sender: Any?) {
        guard let webView = selectedTab?.webView else { return }
        webView.pageZoom = 1.0
    }

    @objc func goBack(_ sender: Any?) {
        navigateBackOrCloseChildTab()
    }

    /// The tab `tab` was opened from, by the one opener rule
    /// (`Space.openerTab(id:)`) in this window's active space.
    func parentTab(for tab: BrowserTab) -> BrowserTab? {
        guard let parentID = tab.parentID else { return nil }
        return activeSpace?.openerTab(id: parentID)
    }

    /// Whether Back does anything here: with a Peek up, whether the Peek has
    /// history; otherwise whether the selected tab has history or an opener
    /// `parentTab(for:)` resolves (`navigateBackOrCloseChildTab`). The
    /// sidebar button and Navigate › Back (`pageCanGoBack`) both read it
    /// (TASK-377).
    var canNavigateBack: Bool {
        guard let tab = selectedTab else { return false }
        if let peek = tab.peekTab { return peek.canGoBack }
        return tab.canGoBack || parentTab(for: tab) != nil
    }

    /// Puts the sidebar Back button in step with `canNavigateBack`: on the
    /// displayed tab's `canGoBack`, and on every store change that can make
    /// an opener resolve or stop resolving (one closing, going dormant,
    /// moving, coming back; a favourite removed or put to sleep).
    func refreshBackButton() {
        tabSidebar.backButton.isEnabled = canNavigateBack
    }

    func navigateBackOrCloseChildTab() {
        if let peek = selectedTab?.peekTab {
            peek.webView?.goBack()
            return
        }
        guard let tab = selectedTab else { return }
        navigateBackOrCloseChildTab(tab)
    }

    /// The Back button's rule for `tab`: back in its history, or, with none,
    /// close it and select the tab it was opened from. The selected tab for
    /// the button and Cmd+[; for a back swipe, the pane whose web view received
    /// it, which in a split need not be the focused one (TASK-325).
    ///
    /// The opener is selected before the tab closes, so the close does not
    /// first move the selection to a neighbour (and wake it) on the way.
    func navigateBackOrCloseChildTab(_ tab: BrowserTab) {
        if tab.canGoBack {
            ensureOwnsWebView()
            // A back to a child's first page pictures the page it leaves, for
            // the forward swipe, as WebKit asks before it goes (TASK-355,
            // TASK-376: `pictureLeavingPageIfNeeded(in:goingTo:)`).
            tab.webView?.goBack()
        } else if let parent = parentTab(for: tab) {
            guard let space = activeSpace else { return }
            // `closeTab` closes normal tabs only; a pinned tab stays. Leaving a
            // selected tab that closes starts no picture in picture.
            let closesSelection = tab.id == selectedTabID && space.tabs.contains { $0.id == tab.id }
            if parent.id != selectedTabID {
                if closesSelection {
                    settlingSelectionForClose { selectTab(id: parent.id) }
                } else {
                    selectTab(id: parent.id)
                }
            }
            store.closeTab(id: tab.id, in: space)
        }
    }

    @objc func goForward(_ sender: Any?) {
        if let peek = selectedTab?.peekTab {
            peek.webView?.goForward()
            return
        }
        ensureOwnsWebView()
        selectedTab?.webView?.goForward()
    }

    @objc func toggleSidebarMode(_ sender: Any?) {
        toggleSidebarAutoHide()
    }

    @objc func reopenClosedTab(_ sender: Any?) {
        guard let space = activeSpace,
              let tab = store.reopenClosedTab(in: space) else { return }
        selectTab(id: tab.id)
    }

    /// The space editor opens in the sidebar (TASK-289), so a hidden sidebar
    /// is shown first, as Show Archived Tabs does.
    func revealSidebarForSpaceEditor() {
        if sidebarItem.isCollapsed {
            toggleSidebarAutoHide()
        }
    }

    // MARK: - Archived Tabs (TASK-119)

    /// Navigate > Show Archived Tabs: reveals a hidden sidebar and slides it to
    /// the Archived Tabs page; with the page already on screen, slides back.
    @objc func showArchivedTabs(_ sender: Any?) {
        guard !isIncognito else { return }
        let wasHidden = sidebarItem.isCollapsed
        if wasHidden {
            toggleSidebarAutoHide()
        }
        if tabSidebar.isShowingArchivePage && !wasHidden {
            tabSidebar.dismissArchivePage(animated: true)
        } else {
            tabSidebar.showArchivePage(animated: true)
        }
    }

    /// Navigate > Clear Archived Tabs…: every space's records, after confirming.
    @objc func clearArchivedTabs(_ sender: Any?) {
        guard !isIncognito else { return }
        let count = store.archiveEntries().count
        guard count > 0 else { return }
        // Closed Quick Detours too (TASK-193.5), filed under their profiles' scopes.
        confirmClearArchive(spaceIDs: store.nonIncognitoSpaces.map(\.id) + store.quickDetourArchiveScopeIDs, count: count)
    }

    /// Restores a closed-tab record from the Archived Tabs page into its own
    /// space — switching this window there if it is not the active one — and
    /// selects it. The space switch already slides the sidebar off the archive
    /// page; otherwise it is dismissed here. A record that cannot come back (a
    /// disabled extension's page) beeps.
    func restoreArchivedTab(recordID: Int64) {
        // A closed Quick Detour reopens as a Quick Detour window on its profile
        // (TASK-193.5); the sidebar leaves the archive page behind it.
        if store.isQuickDetourArchiveRecord(id: recordID) {
            guard QuickDetourWindowController.restore(recordID: recordID, sourceSpace: activeSpace, store: store) != nil
            else {
                NSSound.beep()
                return
            }
            tabSidebar.dismissArchivePage(animated: true)
            return
        }
        guard let tab = store.restoreClosedTab(recordID: recordID) else {
            NSSound.beep()
            return
        }
        if let spaceID = tab.spaceID, spaceID != activeSpaceID {
            setActiveSpace(id: spaceID, selectTab: false)
        }
        selectTab(id: tab.id)
        tabSidebar.dismissArchivePage(animated: true)
    }

    /// Confirms, as a sheet, then permanently deletes the closed-tab records of
    /// `spaceIDs` (`count` of them — the caller's listing).
    func confirmClearArchive(spaceIDs: [UUID], count: Int) {
        guard !spaceIDs.isEmpty, count > 0 else { return }
        let alert = NSAlert()
        alert.messageText = "Clear archived tabs?"
        let tabs = count == 1 ? "1 tab" : "\(count) tabs"
        if spaceIDs.count == 1, let space = store.space(withID: spaceIDs[0]) {
            alert.informativeText = "This permanently deletes \(tabs) from the archive of \u{201C}\(space.emoji) \(space.name)\u{201D}."
        } else {
            alert.informativeText = "This permanently deletes \(tabs) from the archive of all spaces."
        }
        alert.addButton(withTitle: "Clear")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        let clear = { [weak self] in
            self?.store.clearClosedTabRecords(spaceIDs: spaceIDs)
        }
        if let window {
            alert.beginSheetModal(for: window) { response in
                if response == .alertFirstButtonReturn { clear() }
            }
        } else if alert.runModal() == .alertFirstButtonReturn {
            clear()
        }
    }

    @objc func newTab(_ sender: Any?) {
        if let palette = commandPaletteView {
            if palette.isAnchored {
                commandPaletteNavigatesInPlace = false
                palette.switchToCentered()
            } else {
                dismissCommandPalette()
            }
            return
        }
        commandPaletteNavigatesInPlace = false
        showCommandPalette()
    }

    @objc func focusAddressBar(_ sender: Any?) {
        // When peek is open, show peek URL but open a new tab (like Cmd+T)
        commandPaletteNavigatesInPlace = selectedTab?.peekTab == nil
        showCommandPalette(initialText: displayTab?.url?.absoluteString)
    }

    /// Points the palette at the window's active space: the tab it navigates
    /// from, and the profile whose open tabs and history it offers (TASK-209).
    private func scopeCommandPalette(_ palette: CommandPaletteView) {
        palette.activeSpaceID = activeSpaceID
        palette.currentTabID = selectedTab?.id
        palette.profile = activeSpace?.profile
        // The window's profile's history, every space of it (TASK-209).
        palette.historySpaceIDs = PaletteTabScope.historySpaceIDs(profile: activeSpace?.profile, in: store)
    }

    func showCommandPalette(initialText: String? = nil, anchorFrame: NSRect? = nil) {
        guard commandPaletteView == nil else { return }
        let palette = CommandPaletteView()
        palette.delegate = self
        palette.tabStore = store
        palette.localServerDirectory = .shared
        // The registry's commands this window answers (TASK-320).
        palette.commandSource = PaletteCommands.source(for: self)
        scopeCommandPalette(palette)
        commandPaletteView = palette

        // Two scrims: the liquid glass sidebar is partially transparent, so we need
        // one behind the sidebar (on splitViewController.view) and one above the
        // content (on contentContainerView).
        let splitScrim = NSView()
        splitScrim.wantsLayer = true
        splitScrim.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.15).cgColor
        splitScrim.translatesAutoresizingMaskIntoConstraints = false
        splitViewController.view.addSubview(splitScrim, positioned: .below, relativeTo: splitViewController.view.subviews.first)
        NSLayoutConstraint.activate([
            splitScrim.topAnchor.constraint(equalTo: splitViewController.view.topAnchor),
            splitScrim.bottomAnchor.constraint(equalTo: splitViewController.view.bottomAnchor),
            splitScrim.leadingAnchor.constraint(equalTo: splitViewController.view.leadingAnchor),
            splitScrim.trailingAnchor.constraint(equalTo: splitViewController.view.trailingAnchor),
        ])
        splitScrimView = splitScrim

        if selectedTabID != nil {
            let contentScrim = NSView()
            contentScrim.wantsLayer = true
            contentScrim.layer?.backgroundColor = NSColor.black.withAlphaComponent(0.15).cgColor
            contentScrim.translatesAutoresizingMaskIntoConstraints = false
            contentContainerView.addSubview(contentScrim)
            NSLayoutConstraint.activate([
                contentScrim.topAnchor.constraint(equalTo: contentContainerView.topAnchor),
                contentScrim.bottomAnchor.constraint(equalTo: contentContainerView.bottomAnchor),
                contentScrim.leadingAnchor.constraint(equalTo: contentContainerView.leadingAnchor),
                contentScrim.trailingAnchor.constraint(equalTo: contentContainerView.trailingAnchor),
            ])
            contentScrimView = contentScrim
        }

        palette.show(in: window!.contentView!, initialText: initialText, anchorFrame: anchorFrame)
        // The palette appears without animation, so the label goes in the
        // same transaction: no frame shows both.
        updateEmptyStateLabelVisibility()
    }

    /// Hides the empty-state line while the palette is open (TASK-297). A
    /// dismiss that opens a page shows it for no frame: the selection that
    /// follows in the same turn ends the empty state before anything draws.
    private func updateEmptyStateLabelVisibility() {
        emptyStateLabel.isHidden = !isShowingEmptyState || commandPaletteView != nil
    }

    func dismissCommandPalette(restoringFocus: Bool = true) {
        let wasShowing = commandPaletteView != nil
        commandPaletteView?.removeFromSuperview()
        commandPaletteView = nil
        commandPaletteNavigatesInPlace = false
        splitScrimView?.removeFromSuperview()
        splitScrimView = nil
        contentScrimView?.removeFromSuperview()
        contentScrimView = nil
        updateEmptyStateLabelVisibility()
        // The palette's field held first responder; without this the window
        // keeps it and the page gets no keys until clicked (TASK-78).
        if wasShowing && restoringFocus { restoreWebContentFocus() }
    }

    /// The first time a window is shown, AppKit gives keyboard focus to its
    /// first key view — a sidebar control nobody chose, where typing then
    /// lands instead of on the page (TASK-128). Hand it to the page, or to
    /// nothing when there is no page.
    override func showWindow(_ sender: Any?) {
        super.showWindow(sender)
        guard !hasSettledInitialFocus, let window else { return }
        hasSettledInitialFocus = true
        restoreWebContentFocus()
        if let responder = window.firstResponder as? NSView, responder.isDescendant(of: tabSidebar.view) {
            window.makeFirstResponder(nil)
        }
    }

    /// Hands keyboard focus to the page the user is looking at: the presented
    /// peek, else the selected tab — in a split, the focused pane, which is what
    /// `selectedTabID` names. Skipped when this window shows a snapshot instead
    /// of hosting the web view.
    func restoreWebContentFocus() {
        let peekWebView = peekOverlayView != nil ? selectedTab?.peekTab?.webView : nil
        guard let webView = peekWebView ?? selectedTab?.webView,
              let window, webView.window === window else { return }
        window.makeFirstResponder(webView)
    }

    func deselectAllTabs() {
        removeSplitRevealOverlay()
        // Before the selection is cleared: `hidePeekUI` resolves the presented
        // peek through `selectedTab?.peekTab?.webView`, so afterwards it would
        // find nothing to unclaim.
        hidePeekUI()
        selectedTabID = nil
        activeSpace?.selectedTabID = nil
        activeTabSubscriptions.removeAll()
        displayTabSubscriptions.removeAll()
        // Nothing is active: clears the tracker so the next selection is
        // announced with no previous tab rather than a stale one (TASK-51).
        announceExtensionActiveTabIfChanged()
        dragHandle.isHidden = true
        removeContentViews()
        let hasTabs = !(activeSpace?.tabs.isEmpty ?? true) || !(activeSpace?.pinnedEntries.isEmpty ?? true)
        emptyStateLabel.stringValue = hasTabs ? "Where to next?" : "A rare moment of tab peace."
        isShowingEmptyState = true
        tabSidebar.fauxAddressBar.displayText = ""
        tabSidebar.fauxAddressBar.isSecure = true
        refreshBackButton()
        tabSidebar.forwardButton.isEnabled = false
        tabSidebar.reloadButton.isEnabled = false
        tabSidebar.tableView.deselectAll(nil)
        tabSidebar.updateFavoriteSelection(selectedTabID: nil)
        window?.title = "Detour"
    }

    @objc func closeCurrentTab(_ sender: Any?) {
        // If peek overlay is showing, dismiss it instead of closing the tab
        if peekOverlayView != nil {
            closePeekOverlayByUser()
            return
        }

        guard let id = selectedTabID else {
            window?.performClose(sender)
            return
        }

        guard let space = activeSpace else { return }

        // Check if it's a pinned entry
        if let index = space.pinnedEntries.firstIndex(where: { $0.tab?.id == id }) {
            closePinnedTab(at: index)
            return
        }

        // Favorite-backed tabs live only in profile.favorites (not space.tabs or
        // pinnedEntries); closing one discards its backing tab and deselects.
        if let profile = space.profile,
           let fav = profile.favorites.first(where: { $0.tab?.id == id }) {
            store.deactivateFavorite(id: fav.id, profileID: profile.id)
            deselectAllTabs()
            return
        }

        let tabs = currentTabs
        guard let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        closeTab(at: index, wasSelected: true)
    }

    func closePinnedTab(at index: Int) {
        guard let space = activeSpace, index < space.pinnedEntries.count else { return }
        let entry = space.pinnedEntries[index]
        // Settle selection BEFORE discarding the backing tab, mirroring
        // closeTab(at:wasSelected:).
        settlingSelectionForClose { settleSelectionLeaving(pinnedEntry: entry, in: space) }
        // Always make dormant (discard backing tab)
        store.closePinnedTab(id: entry.id, in: space)
    }

    /// Moves selection off `entry`'s backing tab, which is about to stop being
    /// this window's selection — by closing (`closePinnedTab(at:)`, which makes
    /// the entry dormant) or by moving to another space (TASK-38).
    ///
    /// Leaving the focused pane of a pinned split leaves its still-live partner
    /// on screen, so select the partner rather than blanking the window: a close
    /// keeps the group intact (the closed member just goes dormant), and a move
    /// dissolves it but the partner is still there. Otherwise deselect — unlike
    /// a normal tab (`settleSelectionLeaving(tabAt:in:)`) a pinned entry's own
    /// row stays in the sidebar after a close, so there is no neighbour to
    /// advance to.
    func settleSelectionLeaving(pinnedEntry entry: PinnedEntry, in space: Space) {
        if let groupID = entry.splitGroupID,
           let partnerTab = store.pinnedSplitEntries(groupID: groupID, in: space)
               .first(where: { $0.id != entry.id })?.tab {
            selectTab(id: partnerTab.id)
        } else {
            deselectAllTabs()
        }
    }

    func closeTab(at index: Int, wasSelected: Bool, archivedAt: Date? = nil) {
        guard let space = activeSpace else { return }
        let tabs = currentTabs
        guard index >= 0, index < tabs.count else { return }

        if wasSelected {
            settlingSelectionForClose { settleSelectionLeaving(tabAt: index, in: space) }
        }

        store.closeTab(id: tabs[index].id, in: space, archivedAt: archivedAt)
    }

    /// Runs `body`, which moves selection off a tab the caller closes right
    /// after, without starting picture-in-picture for that tab's playing video
    /// (or its peek's). Moving a tab to another space settles selection through
    /// the same helpers but keeps the tab alive, so it does not use this.
    func settlingSelectionForClose(_ body: () -> Void) {
        selectionLeavesClosingTab = true
        defer { selectionLeavesClosingTab = false }
        body()
    }

    /// Moves selection off the tab at `index`, which is about to leave this
    /// window's tab list — by closing (`closeTab(at:wasSelected:)`) or by moving
    /// to another space (TASK-38).
    ///
    /// Called BEFORE the tab leaves `space.tabs`, so the removal observer
    /// (`tabStoreDidRemoveTab`) sees selection already settled and does not also
    /// try to advance it with its own, blunter pick.
    ///
    /// Leaving one pane of a split stays in the split: the surviving partner
    /// wins over the generic adjacent-tab fallback. Otherwise the next tab is
    /// the close order's (`tabCloseSelectionID`: a sibling, then the tab's
    /// opener by `Space.openerTab(id:)` (a pinned tab or favourite included,
    /// TASK-358), else a neighbour), then the first live pinned tab, then the first pinned tile —
    /// which may refuse to wake and then explains itself (TASK-37).
    func settleSelectionLeaving(tabAt index: Int, in space: Space) {
        let tabs = space.tabs
        guard index >= 0, index < tabs.count else { return }
        if let group = store.splitGroup(containing: tabs[index].id, in: space),
           let partner = group.members.first(where: { $0.id != tabs[index].id }) {
            selectTab(id: partner.id)
            return
        }
        let nextID: UUID? = tabCloseSelectionID(
            closingIndex: index,
            tabs: tabs.map { ($0.id, $0.parentID) },
            isOpener: { space.openerTab(id: $0) != nil }
        )
        if let nextID { selectTab(id: nextID) }
        else if let firstLiveEntry = space.pinnedEntries.first(where: { $0.tab != nil }),
                let tab = firstLiveEntry.tab { selectTab(id: tab.id) }
        else if let firstDormantEntry = space.pinnedEntries.first {
            store.activatePinnedEntry(id: firstDormantEntry.id, in: space)
            if let tab = firstDormantEntry.tab { selectTab(id: tab.id) }
            else {
                // A refused tile explains itself (TASK-37).
                deselectAllTabs()
                showDormantTileRefusal(urls: [firstDormantEntry.pinnedURL])
            }
        }
        else { deselectAllTabs() }
    }

    // MARK: - Pin/Unpin

    @objc func togglePinTab(_ sender: Any?) {
        guard !isIncognito else { return }
        guard let tab = selectedTab, let space = activeSpace else { return }
        if let entry = space.pinnedEntries.first(where: { $0.tab?.id == tab.id }) {
            store.unpinTab(id: entry.id, in: space)
            selectTab(id: tab.id)
        } else {
            guard tab.url != nil else { return }
            store.pinTab(id: tab.id, in: space)
            selectTab(id: tab.id)
        }
    }

    // MARK: - Peek Overlay

    // Esc handling for the peek lives here, not on PeekOverlayView: the peek
    // webview holds first responder, and key events the page declines bubble
    // up the webview's responder chain (contentContainerView → window → this
    // controller). Pages that consume Esc — closing a site modal, exiting
    // fullscreen — still win, because WebKit only re-dispatches unhandled
    // events. Depending on how AppKit interprets the event it arrives as a
    // raw keyDown or as cancelOperation, so both are overridden.
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53, peekOverlayView != nil { // Esc
            closePeekOverlayByUser()
            return
        }
        // The page already saw this key and passed on it: end the chain here
        // instead of letting NSResponder beep (TASK-76). Must stay below the Esc
        // branch: with a peek open the peek web view holds first responder, so
        // this guard would otherwise swallow the Esc that closes it.
        if Self.keyWasDeclinedByWebContent(firstResponder: window?.firstResponder) { return }
        // Nothing handled the key. As the last responder, `super` beeps via
        // `noResponderFor(keyDown:)` — or forwards to `nextResponder` if one is
        // installed (tests hang a probe there to observe this fall-through).
        super.keyDown(with: event)
    }

    /// True when the key event arriving here was already offered to — and
    /// declined by — web content, in which case this controller must swallow it.
    ///
    /// The re-dispatch is described above `keyDown`; what it lands on here is
    /// `NSResponder.keyDown` calling `noResponderFor(keyDown:)`, i.e. `NSBeep()`,
    /// so every key any page declined used to beep: arrow keys at a scroll
    /// limit, letters typed with no focused field, YouTube's player hotkeys while
    /// the player is unfocused. Safari swallows declined keys silently; so do we.
    ///
    /// keyDown is the only path that needs this guard. `noResponderFor(_:)`
    /// beeps solely for `keyDown:`, and the other way an unhandled key can reach
    /// the chain — WebKit replaying a saved editor command via
    /// `WebViewImpl::executeSavedCommandBySelector` → `_web_superDoCommandBySelector:`
    /// — is already silent twice over: the selector is e.g. `moveDown:`, not
    /// `keyDown:`, and WebKit installs a `WKResponderChainSink` around that call
    /// expressly to swallow any NSBeep.
    ///
    /// Native first responders (the sidebar table, a text field, the find bar)
    /// return false, so a genuinely unhandled key there still gives feedback.
    ///
    /// Known limit: this samples focus at re-dispatch time, and WebKit's
    /// re-dispatch is an asynchronous reply from the web process. If a mouse
    /// click moves focus to a native view in that window, the replayed key is
    /// delivered to — and judged against — the new responder, so a key the page
    /// declined can still beep. Rare (busy page + click in the same instant) and
    /// the outcome is only the old beep, so it is tolerated rather than tracked
    /// per event.
    static func keyWasDeclinedByWebContent(firstResponder: NSResponder?) -> Bool {
        // On macOS the WKWebView itself normally holds first responder, but walk
        // the ancestor chain anyway so a subview of one (split panes, the peek
        // web view, WebKit's own internals such as the safe-browsing warning
        // view) counts too. Corollary: any native view Detour parents into a web
        // view — today only `linkStatusBar`, via `anchorLinkStatusBar(to:)` —
        // must stay non-focusable, or its declined keys go silent instead of
        // beeping.
        var view = firstResponder as? NSView
        while let current = view {
            if current is WKWebView { return true }
            view = current.superview
        }
        return false
    }

    override func cancelOperation(_ sender: Any?) {
        if peekOverlayView != nil {
            closePeekOverlayByUser()
        }
    }

    /// Takes the peek off screen without destroying it (tab switch, space
    /// switch, ownership loss, window close).
    ///
    /// Announces nothing to the extension contexts (TASK-51): every caller
    /// either selects another tab, deselects everything, or stops showing live
    /// content at all (ownership handed to another window, window closing), and
    /// each of those announces — or is another window's business.
    private func hidePeekUI() {
        guard peekOverlayView != nil else { return }
        peekTabSubscriptions.removeAll()
        if let peekWebView = selectedTab?.peekTab?.webView, peekWebView !== pipContentView {
            peekWebView.removeFromSuperview()
        }
        peekOverlayView?.removeFromSuperview()
        peekOverlayView = nil
        displayTabSubscriptions.removeAll()
        bindDisplayTab()
    }

    private func claimPeekWebView(_ webView: WKWebView) {
        webView.navigationDelegate = self
        webView.uiDelegate = self
        // Edit > Undo in a Peek's field is the Peek page's own (TASK-345),
        // which needs its editing flag. Not `linkHover`: the status bar is
        // the window's page's. Weakly, as for owned pages (TASK-315).
        let ucc = webView.configuration.userContentController
        ucc.removeScriptMessageHandler(forName: Self.editableFieldFocusHandlerName)
        ucc.add(WeakScriptMessageHandler(self), name: Self.editableFieldFocusHandlerName)
    }

    /// Re-presents the selected tab's peek overlay after it was hidden (tab
    /// switch, webview ownership loss, window refocus). Reuses the live peek
    /// tab when one exists — recreating from `peekURL` would discard in-peek
    /// navigation history — and otherwise rebuilds from persisted state.
    private func restorePeekOverlayIfNeeded() {
        guard peekOverlayView == nil, let tab = selectedTab else { return }
        if let existingPeek = tab.peekTab, let peekWebView = existingPeek.webView {
            claimPeekWebView(peekWebView)
            presentPeekWebView(peekWebView, for: existingPeek, clickPoint: nil, animate: false)
            observePeekTab(existingPeek, for: tab)
        } else if let peekURL = tab.peekURL {
            // A recorded Peek URL is Detour's own, as a tab's is (TASK-422).
            showPeekOverlay(url: peekURL, clickPoint: nil, interactionState: tab.peekInteractionState,
                            allowingLocalFile: LocalFile.isFileURL(peekURL))
        }
    }

    /// Mirrors live peek-tab state onto the host tab. Without the URL sink,
    /// `peekURL`/`peekInteractionState` hold open-time values until the next
    /// sleep or window close, so mid-session saves would restore the peek to
    /// the page it was opened at rather than where the user navigated.
    private func observePeekTab(_ peekTab: BrowserTab, for host: BrowserTab) {
        peekTabSubscriptions.removeAll()

        // The favicon may already have landed while the peek UI was hidden (a
        // tab switch drops these subscriptions and `dropFirst` below skips the
        // subscribe-time replay), so mirror it now.
        if mirrorPeekFavicon(from: peekTab, to: host) {
            reloadSelectedTabSidebarCell()
        }

        peekTab.$favicon
            .dropFirst()
            .removeDuplicates(by: ===)
            .receive(on: RunLoop.main)
            .sink { [weak self, weak host] _ in
                guard let self, let host else { return }
                self.mirrorPeekFavicon(from: peekTab, to: host)
                self.reloadSelectedTabSidebarCell()
            }
            .store(in: &peekTabSubscriptions)

        peekTab.$url
            .dropFirst()
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self, weak host] url in
                guard let host, url != nil else { return }
                host.savePeekStateForPersistence()
                self?.store.scheduleSave()
            }
            .store(in: &peekTabSubscriptions)
    }

    /// Mirrors the live peek's favicon onto the host: `peekFaviconURL` so the
    /// parked peek restores with it, and `peekFavicon` so every sidebar
    /// representation of the host — tab rows via `TabStore`'s per-tab
    /// subscriptions, favourite tiles via their own — observes the change in
    /// any window or space page, not only the one hosting the peek. A nil
    /// favicon (mid-navigation, or a page without one) is not mirrored, so the
    /// image and URL stay in lockstep and the previous icon holds until the
    /// new page supplies one. Returns whether anything changed.
    @discardableResult
    private func mirrorPeekFavicon(from peekTab: BrowserTab, to host: BrowserTab) -> Bool {
        guard let favicon = peekTab.favicon, favicon !== host.peekFavicon else { return false }
        host.peekFaviconURL = peekTab.faviconURL
        host.peekFavicon = favicon
        return true
    }

    /// Re-renders the selected tab's sidebar representation — a pinned row, a
    /// normal tab row, or otherwise a favourite tile — so peek-driven state
    /// (the peek favicon badge) tracks the live tab without a reselect. The
    /// tile refresh is a no-op when no favourite is backed by the tab.
    private func reloadSelectedTabSidebarCell() {
        guard let selectedTabID, let space = activeSpace else { return }
        if let pinnedIdx = space.pinnedEntries.firstIndex(where: { $0.tab?.id == selectedTabID }) {
            tabSidebar.reloadPinnedEntry(at: pinnedIdx)
        } else if let tabIdx = space.tabs.firstIndex(where: { $0.id == selectedTabID }) {
            tabSidebar.reloadTab(at: tabIdx)
        } else {
            tabSidebar.refreshFavoriteTile(forTabID: selectedTabID)
        }
    }

    /// `allowingLocalFile` for a file page's link to a file, or a file Peek
    /// Detour recorded itself (TASK-422).
    func showPeekOverlay(url: URL, clickPoint: CGPoint? = nil, interactionState: Data? = nil,
                         allowingLocalFile: Bool = false) {
        guard let tab = selectedTab, let space = activeSpace else { return }
        // A file nobody vouched for is refused before anything changes: an
        // empty Peek would still record it as `peekURL`, which a re-present
        // (`restorePeekOverlayIfNeeded`) trusts as Detour's own.
        if LocalFile.isFileURL(url), !allowingLocalFile { return }

        if let existingPeek = tab.peekTab, let peekWebView = existingPeek.webView {
            if existingPeek.url != url {
                closePeekOverlay()
            } else {
                hidePeekUI()
                claimPeekWebView(peekWebView)
                presentPeekWebView(peekWebView, for: existingPeek, clickPoint: clickPoint, animate: true)
                observePeekTab(existingPeek, for: tab)
                return
            }
        }

        hidePeekUI()

        // Whatever peek object the host still holds goes down before it is
        // replaced: one that still has a web view (a hidden peek, or a live peek
        // whose page differs from the one asked for) is still registered with the
        // extension contexts, and dropping it silently would leave a phantom open
        // tab behind (TASK-50). A peek the host parked was closed at that point
        // and `teardown` is idempotent, so it sends nothing twice (TASK-57).
        // Only a fresh peek to a *different* page than the parked one also drops
        // the parked state (favicon, URL), so the badge can't show the previous
        // peek's icon while the new page loads — or persist it if that page has
        // none.
        if let orphan = tab.peekTab {
            orphan.teardown()
        }
        if url != tab.peekURL {
            tab.clearPeekState()
        }

        let config = space.makeWebViewConfiguration()
        let newPeekTab = BrowserTab(configuration: config)
        guard let peekWebView = newPeekTab.webView else { return }
        claimPeekWebView(peekWebView)
        peekWebView.allowsBackForwardNavigationGestures = true
        // The peek's web view comes from the profile's configuration, so the
        // extension controller injects content scripts into it. Without a
        // didOpenTab the page is not a known tab and every runtime.sendMessage
        // from it fails with "tab not found" (TASK-50). The assignment below is
        // the peek's placement — it is enumerated right after its host — so it
        // reports itself (TASK-52). `teardown()` closes it.
        tab.peekTab = newPeekTab
        // Its loads are visits under the host's space (TASK-306).
        store.recordHistory(ofPeek: newPeekTab)
        reloadSelectedTabSidebarCell()

        observePeekTab(newPeekTab, for: tab)

        presentPeekWebView(peekWebView, for: newPeekTab, clickPoint: clickPoint, animate: true)

        // A file goes through the Peek tab's own load, which arms it for that
        // file (or refuses it); a web page keeps the plain request (TASK-422).
        // Restored entries need no arming: the policy admits them as revisits.
        let loadURL = {
            if LocalFile.isFileURL(url) {
                newPeekTab.load(url, allowingLocalFile: allowingLocalFile)
            } else {
                peekWebView.load(URLRequest(url: url))
            }
        }

        // Restore from interaction state if available, otherwise load URL
        if let interactionState,
           let unarchiver = try? NSKeyedUnarchiver(forReadingFrom: interactionState) {
            unarchiver.requiresSecureCoding = false
            if let state = unarchiver.decodeObject(forKey: NSKeyedArchiveRootObjectKey) {
                peekWebView.interactionState = state
            } else {
                loadURL()
            }
        } else {
            loadURL()
        }

        tab.peekURL = url
        store.scheduleSave()
    }

    /// Sets up peek overlay chrome and adds the peek webview to the view hierarchy.
    private func presentPeekWebView(_ peekWebView: WKWebView, for peek: BrowserTab,
                                    clickPoint: CGPoint?, animate: Bool) {
        assertExtensionRegistered(peek, "the presented peek \(peek.id)")
        let overlay = PeekOverlayView(clickPoint: clickPoint, showsSplitButton: peekCanOpenInSplitView)
        overlay.translatesAutoresizingMaskIntoConstraints = false
        // The Close button and a click outside the panel.
        overlay.onClose = { [weak self] in
            self?.closePeekOverlayByUser()
        }
        overlay.onExpand = { [weak self] in
            self?.expandPeekToNewTab()
        }
        overlay.onSplit = { [weak self] in
            self?.openPeekInSplitView()
        }

        contentContainerView.addSubview(overlay)
        NSLayoutConstraint.activate([
            overlay.topAnchor.constraint(equalTo: contentContainerView.topAnchor),
            overlay.bottomAnchor.constraint(equalTo: contentContainerView.bottomAnchor),
            overlay.leadingAnchor.constraint(equalTo: contentContainerView.leadingAnchor),
            overlay.trailingAnchor.constraint(equalTo: contentContainerView.trailingAnchor),
        ])

        // Place webview in contentContainerView above the overlay, matching the panel insets
        peekWebView.translatesAutoresizingMaskIntoConstraints = false
        peekWebView.wantsLayer = true
        peekWebView.layer?.cornerRadius = 12
        peekWebView.layer?.masksToBounds = true
        contentContainerView.addSubview(peekWebView, positioned: .above, relativeTo: overlay)

        let topC = peekWebView.topAnchor.constraint(equalTo: contentContainerView.topAnchor, constant: 12)
        let bottomC = peekWebView.bottomAnchor.constraint(equalTo: contentContainerView.bottomAnchor, constant: -12)
        let leadingC = peekWebView.leadingAnchor.constraint(equalTo: contentContainerView.leadingAnchor, constant: 64)
        let trailingC = peekWebView.trailingAnchor.constraint(equalTo: contentContainerView.trailingAnchor, constant: -64)
        NSLayoutConstraint.activate([topC, bottomC, leadingC, trailingC])
        peekWebViewTopConstraint = topC
        peekWebViewBottomConstraint = bottomC
        peekWebViewLeadingConstraint = leadingC
        peekWebViewTrailingConstraint = trailingC

        // Force layout so the overlay and shadowContainer have valid frames,
        // then start the animation. This must happen after constraints are activated.
        contentContainerView.layoutSubtreeIfNeeded()

        if animate {
            overlay.animateOpen()

            // Match the open animation on the webview: scale transform in sync + quick fade
            peekWebView.alphaValue = 0
            if let anim = overlay.webViewOpenAnimation(), let layer = peekWebView.layer {
                layer.transform = CATransform3DIdentity
                layer.add(anim, forKey: "openScale")
            }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.1
                context.timingFunction = CAMediaTimingFunction(name: .easeOut)
                context.allowsImplicitAnimation = true
                peekWebView.alphaValue = 1
            }
        }

        peekOverlayView = overlay
        bindDisplayTab()
        // The presented peek is now the window's extension-visible active tab
        // (TASK-51). Present, re-present and restore all land here.
        announceExtensionActiveTabIfChanged()

        // Focus the peek so keyboard input (space, arrows, Esc) targets it
        // immediately instead of the tab's webview behind the overlay.
        window?.makeFirstResponder(peekWebView)
    }

    /// The user closed the presented Peek: the Close button, a click outside
    /// the panel, Escape or Cmd+W. It is recorded like a closed tab first, so
    /// Edit > Undo and Reopen Closed Tab bring it back (TASK-307). The other
    /// ways a Peek goes — hidden by a tab or space switch, expanded into a tab
    /// or a split, replaced, removed by an extension — are not closes the user
    /// can take back, and go through `closePeekOverlay` (or none) directly.
    func closePeekOverlayByUser() {
        if peekOverlayView != nil, let host = selectedTab, let peek = host.peekTab, let space = activeSpace {
            store.recordClosedPeek(peek, host: host, in: space)
        }
        closePeekOverlay()
    }

    /// File > Open Peek in New Tab (Cmd+O, TASK-307): the presented Peek
    /// becomes a tab, as its Open in New Tab button does. The File menu has one
    /// Cmd+O item whose action is this selector: a Quick Detour answers it with
    /// Open in Space (`QuickDetourWindowController.openInDefaultSpace`), a
    /// browser window with this, and `validateMenuItem` names the item for the
    /// window in front.
    @objc func openInDefaultSpace(_ sender: Any?) {
        guard peekOverlayView != nil else { return }
        expandPeekToNewTab()
    }

    /// The Cmd+O item's title in a browser window with a Peek up.
    static let openPeekInNewTabMenuItemTitle = "Open Peek in New Tab"

    /// Closes and destroys the peek tab. Used when the user explicitly dismisses
    /// (through `closePeekOverlayByUser`), and the close path
    /// `BrowserTab.close(for:)` uses when an extension removes a presented peek.
    func closePeekOverlay() {
        guard let overlay = peekOverlayView else { return }
        let tab = selectedTab
        let peekTab = tab?.peekTab
        peekTabSubscriptions.removeAll()
        tab?.clearPeekState()
        reloadSelectedTabSidebarCell()
        store.scheduleSave()
        peekOverlayView = nil
        bindDisplayTab()
        // Activation reverts to the host behind the overlay (TASK-51).
        announceExtensionActiveTabIfChanged()
        overlay.animateClose {
            overlay.removeFromSuperview()
        }
        // Fade out the webview, then tear the peek tab down like any other
        // closed tab (pauses media, removes observers, releases the webview).
        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.15
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            context.allowsImplicitAnimation = true
            peekTab?.webView?.alphaValue = 0
        }, onMain: {
            peekTab?.teardown()
        })
        // Safety net: tear down even if animation completion doesn't fire
        // (teardown is idempotent)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak overlay] in
            overlay?.removeFromSuperview()
            peekTab?.teardown()
        }
        // Restore first responder to the web view
        if let webView = tab?.webView {
            window?.makeFirstResponder(webView)
        }
    }

    private func expandPeekToNewTab() {
        guard let overlay = peekOverlayView,
              let oldPeekTab = selectedTab?.peekTab,
              let webView = oldPeekTab.webView,
              let space = activeSpace else {
            closePeekOverlay()
            return
        }

        // Clear peek state on original tab. The peek BrowserTab is dropped here
        // while its web view lives on inside the new tab below, so close it
        // first: two open tabs sharing one web view would leave WebKit mapping
        // the page to the dead one (TASK-50). The new tab reports itself when
        // `addTab` places it in `space.tabs` (TASK-52).
        peekTabSubscriptions.removeAll()
        ExtensionTabLifecycle.didClose(oldPeekTab)
        selectedTab?.clearPeekState()
        reloadSelectedTabSidebarCell()
        store.scheduleSave()

        displayTabSubscriptions.removeAll()

        // Create tab with the existing webview
        let tab = store.addTab(in: space, webView: webView, parentID: selectedTabID)

        // Clear peek references so selectTab won't double-dismiss
        peekOverlayView = nil

        // Animate webview constraints from peek insets to full content area

        // Animate corner radius with matching timing
        if let layer = webView.layer {
            let radiusAnim = CABasicAnimation(keyPath: "cornerRadius")
            radiusAnim.fromValue = 12
            radiusAnim.toValue = 0
            radiusAnim.duration = 0.6
            radiusAnim.timingFunction = CAMediaTimingFunction(controlPoints: 0.175, 0.885, 0.32, 1.1)
            layer.add(radiusAnim, forKey: "cornerRadius")
            layer.cornerRadius = 0
        }

        // Animate constraints using animator proxy
        NSAnimationContext.runAnimationGroup({ [weak self] context in
            context.duration = 0.6
            context.timingFunction = CAMediaTimingFunction(controlPoints: 0.175, 0.885, 0.32, 1.1)
            self?.peekWebViewTopConstraint?.animator().constant = 0
            self?.peekWebViewBottomConstraint?.animator().constant = 0
            self?.peekWebViewLeadingConstraint?.animator().constant = 0
            self?.peekWebViewTrailingConstraint?.animator().constant = 0
        }, onMain: { [weak self] in
            guard let self else { return }
            webView.layer?.masksToBounds = false
            // Finalize: select the tab (sets up delegates, ownership, subscriptions)
            self.selectTab(id: tab.id)
        })

        // Fade out peek chrome AFTER starting the constraint animation
        overlay.animateClose {
            overlay.removeFromSuperview()
        }
    }

    /// Whether the Peek's host can take the Peek into a split: not when the
    /// host is already a pane of one, normal or pinned (TASK-185).
    var peekCanOpenInSplitView: Bool {
        guard let host = selectedTab, let space = activeSpace else { return false }
        return store.splitOpening(from: host.id, in: space) != nil
    }

    /// Open in Split View (TASK-185): the Peek's page becomes the right pane of
    /// a split, handing over the Peek's own web view so its history survives.
    /// An ungrouped normal host becomes the left pane; a favourite or pinned
    /// host stays where it is, and the split opens in the normal section with a
    /// copy of the host on the left. The right pane ends selected and focused.
    func openPeekInSplitView() {
        guard let overlay = peekOverlayView,
              let host = selectedTab,
              let oldPeekTab = host.peekTab,
              let webView = oldPeekTab.webView,
              let space = activeSpace else {
            closePeekOverlay()
            return
        }
        // Decided before anything is handed over. The host can have joined a
        // split since the button was shown (a sidebar drop while the Peek is up).
        guard let opening = store.splitOpening(from: host.id, in: space) else {
            overlay.showsSplitButton = false
            return
        }

        // The hand-off sequence of `expandPeekToNewTab`: the Peek is closed for
        // the extension contexts before its web view joins a tab (TASK-50/52).
        peekTabSubscriptions.removeAll()
        ExtensionTabLifecycle.didClose(oldPeekTab)
        host.clearPeekState()
        reloadSelectedTabSidebarCell()
        store.scheduleSave()

        displayTabSubscriptions.removeAll()

        // Selected once the glide below ends, so not a background tab.
        let pane: BrowserTab = withoutBackgroundTabToast {
            switch opening {
            case .besideTab:
                store.addTabInSplit(with: host.id, webView: webView, in: space)
                    ?? store.addTab(in: space, webView: webView, parentID: host.id)
            case .inNormalSection:
                store.addSplitInNormalSection(copying: host.id, rightPane: .webView(webView), in: space)
                    ?? store.addTab(in: space, webView: webView, parentID: host.id)
            }
        }

        peekOverlayView = nil

        // Glide the page from the Peek panel to where the right pane will be.
        let bounds = contentContainerView.bounds
        let target = splitPaneRects(in: bounds, inset: hostedSplitIsFullBleed ? 0 : UIConstants.splitPaneInset,
                                    gap: UIConstants.splitPaneGap, fraction: 0.5).right
        if let layer = webView.layer {
            let radiusAnim = CABasicAnimation(keyPath: "cornerRadius")
            radiusAnim.fromValue = layer.cornerRadius
            radiusAnim.toValue = hostedSplitCornerRadius
            radiusAnim.duration = 0.35
            radiusAnim.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            layer.add(radiusAnim, forKey: "cornerRadius")
            layer.cornerRadius = hostedSplitCornerRadius
        }
        NSAnimationContext.runAnimationGroup({ [weak self] context in
            context.duration = 0.35
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            self?.peekWebViewTopConstraint?.animator().constant = bounds.maxY - target.maxY
            self?.peekWebViewBottomConstraint?.animator().constant = bounds.minY - target.minY
            self?.peekWebViewLeadingConstraint?.animator().constant = target.minX - bounds.minX
            self?.peekWebViewTrailingConstraint?.animator().constant = target.maxX - bounds.maxX
        }, onMain: { [weak self] in
            guard let self else { return }
            // The pane's container gives it its corners from here on.
            webView.layer?.cornerRadius = 0
            webView.layer?.masksToBounds = false
            // A tab the user picked during the glide keeps the selection.
            guard self.selectedTabID == host.id else { return }
            self.selectTab(id: pane.id)
            if pane.id == self.selectedTabID, let paneWebView = pane.webView, paneWebView.window === self.window {
                self.window?.makeFirstResponder(paneWebView)
            }
        })

        overlay.animateClose {
            overlay.removeFromSuperview()
        }
    }

}

// MARK: - NSMenuItemValidation

extension BrowserWindowController: NSMenuItemValidation {
    /// Edit > Undo, and Cmd+Z once a page has left it (TASK-345): the
    /// focused page's own undo while an editable element in it has focus,
    /// else the browser's. While another window that is not a browser
    /// window has the keys, only that window's own undo (TASK-349).
    @objc func browserUndo(_ sender: Any?) {
        if let keyWindow = nonBrowserKeyWindow { return FieldUndo.undo(in: keyWindow) }
        guard let undoManager = editUndoManager, undoManager.canUndo else { return }
        undoManager.undo()
    }

    @objc func browserRedo(_ sender: Any?) {
        if let keyWindow = nonBrowserKeyWindow { return FieldUndo.redo(in: keyWindow) }
        guard let undoManager = editUndoManager, undoManager.canRedo else { return }
        undoManager.redo()
    }

    /// The key window whose own undo Edit > Undo and Redo run when they
    /// reached this window although another window that is not a browser
    /// window has the keys (a popover shown from it, a window that never
    /// becomes main): `FieldUndo.keyWindowHandingUndo(to:in:)`, TASK-349.
    var nonBrowserKeyWindow: NSWindow? { FieldUndo.keyWindowHandingUndo(to: self, in: window) }

    /// Whose undo Edit > Undo and Redo run (TASK-345).
    enum UndoTarget: Equatable {
        /// The focused page's own (its edits), never the browser's list.
        case page
        /// `TabStore.undoManager`: closed and moved tabs, and the like.
        case browser
    }

    /// `focusedPageIsEditing`: nil when no page is the window's first
    /// responder (focus in the palette, the find bar), else whether an
    /// editable element in it has focus. A page with none focused had the key
    /// first and left it, so the browser's undo runs. `isKeyWindow`: whether
    /// this window has the keys (or no window does: a menu command sent to it
    /// with the app in the background). A window that is not a browser window
    /// and has the keys gets its own undo before this is asked
    /// (`nonBrowserKeyWindow`); another browser window's keys still leave a
    /// page here alone, never undoing typing in a page the user is not in.
    static func undoTarget(focusedPageIsEditing: Bool?, isKeyWindow: Bool) -> UndoTarget {
        focusedPageIsEditing == true && isKeyWindow ? .page : .browser
    }

    /// The page whose own undo Edit > Undo runs now, if any.
    private var editingPageWebView: BrowserWebView? { BrowserWebView.editingPage(in: window) }

    private var editUndoManager: UndoManager? {
        if let page = editingPageWebView { return page.undoManager }
        return store.undoManager
    }

    /// The registry's rule for the item's command, in this window, after
    /// retitling it (TASK-320): `BrowserCommands` holds what this method
    /// used to answer item by item. Items that are no command are enabled.
    /// Undo and Redo while another window has the keys are that window's
    /// (`nonBrowserKeyWindow`).
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if let answer = FieldUndo.validateForKeyWindow(menuItem, handingUndoTo: self, in: window) { return answer }
        return BrowserCommands.validate(menuItem, in: self)
    }
}

// MARK: - CommandContext

/// The facts the registry's rules read, about this window (TASK-320). Each
/// is computed when a rule asks for it: menu validation runs per item, and
/// on the key-equivalent path, and some facts read the session database.
extension BrowserWindowController: CommandContext {
    var commandWindowKind: CommandWindowKind { isIncognito ? .private : .normal }
    var hasSelectedTab: Bool { selectedTab != nil }
    var selectedTabHasURL: Bool { selectedTab?.url != nil }

    var selectedTabIsPinned: Bool {
        guard let tab = selectedTab else { return false }
        return activeSpace?.pinnedEntries.contains(where: { $0.tab?.id == tab.id }) ?? false
    }

    var isPeekShowing: Bool { peekOverlayView != nil }

    /// Back's rule here is the sidebar button's: history, or an opener to
    /// close the tab to (TASK-377).
    var pageCanGoBack: Bool { canNavigateBack }

    var isEditingPageText: Bool { editingPageWebView != nil }

    var canUndoPageEdit: Bool { editingPageWebView?.undoManager?.canUndo ?? false }
    var canRedoPageEdit: Bool { editingPageWebView?.undoManager?.canRedo ?? false }
    var pageUndoTitle: String { editingPageWebView?.undoManager?.undoMenuItemTitle ?? "Undo" }
    var pageRedoTitle: String { editingPageWebView?.undoManager?.redoMenuItemTitle ?? "Redo" }

    var canUndoBrowserAction: Bool { store.undoManager.canUndo }
    var canRedoBrowserAction: Bool { store.undoManager.canRedo }
    var browserUndoTitle: String { store.undoManager.undoMenuItemTitle }
    var browserRedoTitle: String { store.undoManager.redoMenuItemTitle }

    var hasClosedTabToReopen: Bool {
        guard let space = activeSpace else { return false }
        return store.canReopenClosedTab(in: space)
    }

    var hasArchivedTabs: Bool { store.hasClosedTabRecords() }
    var hasNextSpace: Bool { canNavigateSpace(offset: 1) }
    var hasPreviousSpace: Bool { canNavigateSpace(offset: -1) }

    /// Next Tab and Previous Tab are both enabled by whether there is a row
    /// after this one: the stops wrap around, so that is whether there is
    /// another row at all.
    var hasTabToStepTo: Bool {
        tabNavigationTarget(in: tabNavigationStops(), selectedTabID: selectedTabID, offset: 1) != nil
    }

    var selectedTabIsInSplit: Bool {
        guard let tab = selectedTab, let space = activeSpace else { return false }
        return store.splitGroup(containing: tab.id, in: space) != nil
    }

    /// The palette's choices for a parameterised command in this window
    /// (TASK-320 AC #3), by the rules in `CommandChoices`.
    func commandChoices(for id: CommandID) -> [CommandChoice] {
        switch id {
        case BrowserCommands.switchToSpace.id:
            return CommandChoices.switchToSpace(spaces: commandSpaceFacts, activeSpaceID: activeSpaceID,
                                                windowIsPrivate: isIncognito, windowProfileID: activeSpace?.profileID)
        case BrowserCommands.moveTabToSpace.id:
            guard let source = activeSpace, let tabID = selectedTab?.id else { return [] }
            let entry = source.pinnedEntries.first { $0.tab?.id == tabID }
            let store = store
            return CommandChoices.moveTabToSpace(
                spaces: commandSpaceFacts, activeSpaceID: activeSpaceID, windowIsPrivate: isIncognito,
                windowProfileID: source.profileID,
                canMove: { spaceID in
                    // What the store would do with it (TASK-37/38).
                    guard let destination = store.space(withID: spaceID) else { return false }
                    if let entry { return store.canMovePinnedEntry(id: entry.id, from: source, to: destination) }
                    return store.canMoveTab(id: tabID, from: source, to: destination)
                })
        case BrowserCommands.splitWithTab.id:
            guard let space = activeSpace else { return [] }
            let tabs = space.tabs.map {
                CommandChoices.TabFacts(id: $0.id, title: $0.title, url: $0.url?.absoluteString, favicon: $0.favicon,
                                        isInSplit: $0.splitGroupID != nil)
            }
            return CommandChoices.splitWithTab(tabs: tabs, selectedTabID: selectedTab?.id)
        case BrowserCommands.showExtensionPopup.id:
            // The window's profile's only; with no space, none (the menu's
            // list for no key window is every profile's).
            guard let profileID = activeSpace?.profileID else { return [] }
            let extensions = ExtensionMenuItems.extensions(inProfile: profileID)
            return CommandChoices.extensions(Self.extensionFacts(extensions)) { id in
                extensions.first { $0.id == id }.map(ExtensionMenuItems.hasPopup) ?? false
            }
        case BrowserCommands.extensionOptions.id:
            guard let profileID = activeSpace?.profileID else { return [] }
            let profile = activeSpace?.profile
            let extensions = ExtensionMenuItems.extensions(inProfile: profileID)
            return CommandChoices.extensions(Self.extensionFacts(extensions)) { id in
                extensions.first { $0.id == id }.map { ExtensionMenuItems.hasOptions($0, in: profile) } ?? false
            }
        default:
            return []
        }
    }

    /// The store's spaces, in Settings › Spaces order, as the choice rules read them.
    private var commandSpaceFacts: [CommandChoices.SpaceFacts] {
        store.spaces.map {
            CommandChoices.SpaceFacts(id: $0.id, name: $0.name, emoji: $0.emoji, isIncognito: $0.isIncognito,
                                      profileID: $0.profileID, profileName: $0.profile?.name)
        }
    }

    private static func extensionFacts(_ extensions: [WebExtension]) -> [CommandChoices.ExtensionFacts] {
        extensions.map {
            CommandChoices.ExtensionFacts(id: $0.id, name: ExtensionManager.shared.displayName(for: $0.id), icon: $0.icon)
        }
    }
}

/// A view that never takes mouse events: the split-formation veneer's
/// container (purely visual, over the live panes) and the sidebar's edge
/// hover strip (a tracking area only).
private final class ClickThroughView: NSView {
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Split view hosting a split tab pair. The divider is an invisible
/// `splitPaneGap`-thick strip so the rounded pane cards sit visually apart;
/// it also gives the resize cursor a wider grab area than a thin divider.
private final class HostedSplitView: NSSplitView {
    /// The focused-pane border color is appearance-dependent (black/white) and
    /// baked into the layer as a CGColor — re-derive it on light/dark switches.
    var onEffectiveAppearanceChange: (() -> Void)?

    override var dividerThickness: CGFloat { UIConstants.splitPaneGap }
    override func drawDivider(in rect: NSRect) {}

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        onEffectiveAppearanceChange?()
    }
}

// MARK: - NSSplitViewDelegate (hosted split tabs)

// Delegate for `hostedSplitView` only — the window's sidebar/content split is
// managed by its own NSSplitViewController. Guard every method on identity.
extension BrowserWindowController: NSSplitViewDelegate {
    func splitView(_ splitView: NSSplitView, constrainMinCoordinate proposedMinimumPosition: CGFloat,
                   ofSubviewAt dividerIndex: Int) -> CGFloat {
        guard splitView === hostedSplitView else { return proposedMinimumPosition }
        return (splitView.bounds.width - splitView.dividerThickness) * 0.2
    }

    func splitView(_ splitView: NSSplitView, constrainMaxCoordinate proposedMaximumPosition: CGFloat,
                   ofSubviewAt dividerIndex: Int) -> CGFloat {
        guard splitView === hostedSplitView else { return proposedMaximumPosition }
        return (splitView.bounds.width - splitView.dividerThickness) * 0.8
    }

    func splitViewDidResizeSubviews(_ notification: Notification) {
        guard let split = notification.object as? NSSplitView,
              split === hostedSplitView else { return }
        updateSplitPaneShadowPaths()
        guard !isApplyingSplitLayout else { return }
        // A fraction claimed before the split had geometry gets applied on the
        // first real layout — committing here would persist the 50/50 default.
        if let pending = pendingSplitFraction {
            applySplitFraction(pending, to: split)
            return
        }
        // Self-repair: the panes must tile the split's bounds. If a frame-
        // history bug ever leaves a pane collapsed or the pair short of the
        // full width (a dead white region), re-apply the stored fraction —
        // applySplitFraction frames both panes explicitly — instead of
        // committing the broken geometry as the new fraction.
        if panesAreMistiled(in: split) {
            let fraction = activeSpace.flatMap { space in
                selectedTab.flatMap { store.splitFraction(containing: $0.id, in: space) }
            } ?? 0.5
            applySplitFraction(fraction, to: split)
            return
        }
        scheduleSplitFractionCommit(for: split)
    }

    /// Whether the two panes fail to tile the split view: a collapsed pane or
    /// uncovered width. The 1pt tolerance keeps ordinary resize rounding from
    /// ever triggering a repair.
    private func panesAreMistiled(in split: NSSplitView) -> Bool {
        let panes = split.arrangedSubviews
        guard panes.count == 2 else { return false }
        let covered = panes[0].frame.width + panes[1].frame.width + split.dividerThickness
        return abs(covered - split.bounds.width) > 1
            || panes[0].frame.width < 1 || panes[1].frame.width < 1
    }

    /// Debounced divider→model write: no undo, save-only (via setSplitFraction).
    /// Window resizes keep proportions, so the recomputed fraction matches the
    /// stored one and the unchanged-guard skips those. The group is resolved at
    /// schedule time so a flush during content teardown (when selection may
    /// already have moved) still writes to the right group.
    private func scheduleSplitFractionCommit(for split: NSSplitView) {
        let available = split.bounds.width - split.dividerThickness
        // Two live panes required: a mid-teardown split (a pinned member going
        // dormant pulls its container out, stretching the survivor to full
        // width) would otherwise commit that stretch as the group's fraction —
        // the pinned group outlives the dormant member, so splitGroup still
        // resolves here.
        guard available > 0, split.arrangedSubviews.count == 2,
              let leftPane = split.arrangedSubviews.first,
              let space = activeSpace, let tab = selectedTab,
              let group = store.splitGroup(containing: tab.id, in: space) else { return }
        // Cancel before the unchanged-guard: dragging away and back to the
        // stored fraction must also drop the stale in-between commit.
        splitFractionCommit?.cancel()
        splitFractionCommit = nil

        let fraction = Double(leftPane.frame.width / available)
        let stored = store.splitFraction(containing: tab.id, in: space) ?? 0.5
        guard abs(stored - fraction) > 0.001 else { return }

        let groupID = group.groupID
        // Clear the slot as we fire so a later flush/close doesn't re-perform()
        // this already-committed fraction over a newer value. Unconditional is
        // safe: on the serial main queue a superseded item is cancelled before
        // it can run, and the flush path nils the slot before perform().
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.splitFractionCommit = nil
            self.store.setSplitFraction(groupID: groupID, fraction: fraction, in: space)
        }
        splitFractionCommit = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }
}

// MARK: - NSWindowDelegate

extension BrowserWindowController: NSWindowDelegate {
    func windowDidBecomeKey(_ notification: Notification) {
        // Update extension manager's active space for chrome.tabs.query({currentWindow: true})
        if let spaceID = activeSpaceID {
            ExtensionManager.shared.lastActiveSpaceID = spaceID
            // Open in's "most recently used space" (TASK-193.3); Private
            // spaces are not recorded.
            store.noteSpaceUsed(spaceID)
        }

        if let tab = selectedTab {
            claimWebView(for: tab)
            // Restore peek overlay if the tab has one and we don't already
            // have it showing. Goes through the shared restore path so a live
            // peek (possibly navigated away from `peekURL`) is reused rather
            // than destroyed and recreated at its opening URL.
            restorePeekOverlayIfNeeded()
            // After the peek is back, so a presented peek is what gets focus.
            focusWebContentIfUnheld()
        }
    }

    func windowDidResignKey(_ notification: Notification) {
        hoverCard.dismiss()
    }

    // The hosted split's chrome differs between windowed (inset rounded
    // cards) and fullscreen (full bleed, square) — re-derive on transitions.
    func windowDidEnterFullScreen(_ notification: Notification) {
        refreshHostedSplitChromeForFullScreenChange()
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        refreshHostedSplitChromeForFullScreenChange()
    }

    private func refreshHostedSplitChromeForFullScreenChange() {
        guard let split = hostedSplitView else { return }
        split.frame = hostedSplitFrame
        updateSplitPaneFocus()
    }

    /// A Private window's list of downloads goes with the window, so its
    /// downloads still in flight are cancelled when it closes; the user is
    /// asked first (`PrivateDownloadClosePolicy`, TASK-156). Only
    /// `performClose` comes through here. A window closed with `close()` (an
    /// extension's `windows.remove`) is not asked about, and
    /// `DownloadManager.discardIncognitoDownloads` cancels its downloads when
    /// the space goes.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        let manager = DownloadManager.shared
        let closing = PrivateDownloadClosePolicy.Closing.window(downloadScope)
        let inFlight = manager.privateDownloadsInFlight(closing: closing).count
        switch PrivateDownloadClosePolicy.decision(inFlightCount: inFlight) {
        case .close:
            return true
        case .confirm(let prompt):
            guard confirmClosingWithPrivateDownloads(prompt) else { return false }
            manager.cancelPrivateDownloads(closing: closing)
            return true
        }
    }

    /// The default `confirmClosingWithPrivateDownloads`. Return closes the
    /// window, Escape keeps it.
    static func runPrivateDownloadCloseAlert(_ prompt: PrivateDownloadClosePolicy.Prompt) -> Bool {
        let alert = NSAlert()
        alert.messageText = prompt.messageText
        alert.informativeText = prompt.informativeText
        alert.alertStyle = .warning
        alert.addButton(withTitle: prompt.closeButtonTitle)
        alert.addButton(withTitle: prompt.keepButtonTitle).keyEquivalent = "\u{1b}"
        return alert.runModal() == .alertFirstButtonReturn
    }

    func windowWillClose(_ notification: Notification) {
        hasClosed = true
        navigationSwipeContentWillChange()
        if let automationObserver {
            NotificationCenter.default.removeObserver(automationObserver)
            self.automationObserver = nil
        }
        if let automationInputObserver {
            NotificationCenter.default.removeObserver(automationInputObserver)
            self.automationInputObserver = nil
        }
        if let webContentClickMonitor {
            NSEvent.removeMonitor(webContentClickMonitor)
            self.webContentClickMonitor = nil
        }
        hoverCard.dismiss()
        selectedTab?.savePeekStateForPersistence()
        recentTabSwitcher?.invalidate()
        stopSidebarHoverTimers()
        // The tab leaves the screen with the window; see `setActiveSpace`.
        if let outgoing = selectedTab {
            stampDeselected(outgoing)
        }
        hidePeekUI()
        // Detach the script message handlers we added to the owned web view's
        // userContentController, so the page stops reporting to a closed window.
        // They hold this controller weakly (TASK-315), so this is not what
        // frees it.
        releaseOwnedWebViewHandlers()
        // Not behind that method's ownership guard: this window is still the
        // delegate of tabs it selected earlier even when another window has
        // since claimed its selected tab.
        handBackNavigationDelegates()
        flushPendingSplitFractionCommit()
        store.saveNow()
        store.removeObserver(self)
        NotificationCenter.default.removeObserver(self)

        if isIncognito, let spaceID = incognitoSpaceID {
            store.removeIncognitoSpace(id: spaceID)
        }
    }

    /// Remove the script message handlers this controller registered on the
    /// currently-owned tab's web view, so its page stops reporting to this
    /// window. The handlers hold the window weakly (TASK-315).
    private func releaseOwnedWebViewHandlers() {
        guard ownsWebView, let tab = selectedTab else { return }
        for member in splitMembers(of: tab) {
            guard let webView = member.webView else { continue }
            releaseScriptHandlers(of: webView)
            // No window hosts it now: WebKit's own gesture back (TASK-325).
            resetNavigationSwipeMode(of: webView)
        }
    }

    /// `wireOwnedWebView` (and `claimPeekWebView`) made this window the
    /// navigation delegate of every web view it ever hosted, and nothing clears
    /// that on a tab switch — `tab(owning:)` relies on it to keep reaching tabs
    /// of spaces this window moved away from. The reference is weak, so once
    /// the window is gone those web views would have no delegate at all: no
    /// content-blocker preferences on the next load (TASK-69), no commit or
    /// failure bookkeeping (TASK-114, TASK-122) until another window claims
    /// them. Hand each one back to its tab, which is its own delegate while
    /// unclaimed. Same collections as `TabStore.tab(hostingPeek:)`.
    private func handBackNavigationDelegates() {
        let hosts = store.spaces.flatMap { $0.tabs + $0.pinnedTabs } + store.profiles.flatMap(\.favoriteTabs)
        for tab in hosts + hosts.compactMap(\.peekTab) {
            if let webView = tab.webView, webView.navigationDelegate === self {
                webView.navigationDelegate = tab
            }
        }
    }
}



// MARK: - CommandPaletteDelegate

extension BrowserWindowController: CommandPaletteDelegate {
    func commandPalette(_ palette: CommandPaletteView, didSubmitInput input: String) {
        if let url = directURL(from: input) {
            paletteLoadURL(url, typed: true)
        } else {
            let engine = activeSpace?.profile?.searchEngine ?? .google
            guard let url = engine.searchURL(for: input) else { return }
            paletteLoadURL(url, typed: false)
        }
    }

    func commandPalette(_ palette: CommandPaletteView, didSubmitSearch query: String) {
        let engine = activeSpace?.profile?.searchEngine ?? .google
        guard let url = engine.searchURL(for: query) else { return }
        paletteLoadURL(url, typed: false)
    }

    func commandPalette(_ palette: CommandPaletteView, didSubmitSiteSearch url: URL) {
        paletteLoadURL(url, typed: false)
    }

    private func paletteLoadURL(_ url: URL, typed: Bool) {
        let navigateInPlace = commandPaletteNavigatesInPlace
        dismissCommandPalette()
        // A URL the user typed may be a local file (TASK-421); a search or
        // site-search URL is built from a template, never typed.
        openTypedURL(url, typed: typed, navigateInPlace: navigateInPlace, allowingLocalFile: typed)
    }

    /// What submitting `url` in the palette does once it is dismissed: load it
    /// in the selected tab (`navigateInPlace`, Cmd+L) or a new tab (Cmd+T),
    /// with Link Routes applied to a routable new-tab URL. Also the automation
    /// endpoint's `open_url` (TASK-228.1), so a scripted URL behaves as typed.
    /// True when a Link Route sent it elsewhere. `allowingLocalFile` is for
    /// the palette only: a `file://` URL the user typed loads (TASK-421);
    /// automation's never reaches here.
    @discardableResult
    func openTypedURL(_ url: URL, typed: Bool, navigateInPlace: Bool, allowingLocalFile: Bool = false) -> Bool {
        // Again once the target is hosted: a new tab's web view only joins the
        // window in `selectTab`, and an in-place load may first reclaim it.
        defer { restoreWebContentFocus() }

        // Typed input is the user's own, so an internal page they asked for is
        // armed rather than refused by `load(_:)` — which is what keeps every
        // *other* caller of `load(_:)` (extensions, links, other apps) out of
        // it (TASK-86).
        let internalPage = InternalPage(url: url)

        // Link Routes (TASK-191.4): a URL (not a search) submitted in
        // new-tab mode that a route sends to another space, or a Private
        // window, opens there as a link from another app would. Navigating in
        // place (Cmd+L, the address bar) never routes: the user picked the tab
        // (with no tab selected, it opens a new one below, and routes as one).
        if typedURLIsRoutable(url, isSearch: !typed, navigatesInPlace: navigateInPlace && selectedTab != nil),
           let appDelegate = NSApp.delegate as? AppDelegate,
           let decision = routedTypedDecision(for: url) {
            appDelegate.openLink(url, routedTo: decision, typed: typed, allowingLocalFile: allowingLocalFile)
            return true
        }

        if navigateInPlace, let tab = selectedTab {
            ensureOwnsWebView()
            if let internalPage {
                tab.loadInternalPage(internalPage)
            } else {
                tab.load(url, typed: typed, allowingLocalFile: allowingLocalFile)
            }
        } else {
            guard let space = activeSpace else { return false }
            if let internalPage {
                let tab = store.addTab(in: space, internalPage: internalPage)
                selectTab(id: tab.id)
                return false
            }
            let tab = store.addTab(in: space)
            selectTab(id: tab.id)
            tab.load(url, typed: typed, allowingLocalFile: allowingLocalFile)
        }
        return false
    }

    func commandPaletteDidDismiss(_ palette: CommandPaletteView) {
        dismissCommandPalette()
    }

    func commandPalette(_ palette: CommandPaletteView, didRequestSwitchToTab tabID: UUID, in spaceID: UUID) {
        dismissCommandPalette()
        if activeSpaceID != spaceID {
            setActiveSpace(id: spaceID)
        }
        selectTab(id: tabID)
        restoreWebContentFocus()
    }

    /// A command row (TASK-320): the palette goes first, giving the page its
    /// focus back as any dismissal does (New Tab and Open Location… also
    /// read whether a palette is up), then the command runs in this window
    /// through its menu item, validated as a click on it would be, sent to
    /// this controller when it is one of its commands (the rule that offered
    /// it is this controller's).
    ///
    /// A choice from a command's chip (`argument`, AC #3) runs the command on
    /// it as the menu item for that value does (a Spaces menu item, the
    /// sidebar's Move to submenu, an extension's submenu).
    func commandPalette(_ palette: CommandPaletteView, didRequestCommand id: CommandID, argument: CommandArgument?) {
        dismissCommandPalette()
        guard let window, let command = BrowserCommands.command(withID: id) else { return }
        // Refused (state changed since the row was offered, or the choice is
        // gone): a beep, as a disabled menu item's key equivalent gives.
        if !CommandDispatch.performFromPalette(command, argument: argument, in: window, menu: NSApp.mainMenu,
                                               controller: self) {
            NSSound.beep()
        }
        // Again once a choice has run, as after switching to a tab: Split
        // with Tab re-hosts the selected tab's web view in the split, which
        // leaves nothing focused (measured), and a move selects another tab.
        if argument != nil { restoreWebContentFocus() }
    }
}

// MARK: - FindBarDelegate

extension BrowserWindowController: FindBarDelegate {
    func findBar(_ bar: FindBarView, searchFor text: String, backwards: Bool) {
        performFind(text, backwards: backwards)
    }

    func findBarDidDismiss(_ bar: FindBarView) {
        dismissFindBar(nil)
    }
}

// MARK: - WKScriptMessageHandler

extension BrowserWindowController: WKScriptMessageHandler {
    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        if message.name == "linkHover", let urlString = message.body as? String {
            // Only a page this window shows: one it left handlers on by a path
            // `removeContentViews` missed must not drive this status bar.
            guard message.webView?.isDescendant(of: contentContainerView) == true else { return }
            if urlString.isEmpty {
                linkStatusBar.hide()
            } else {
                linkStatusBar.show(url: urlString)
            }
        } else if message.name == "editableFieldFocus", let editing = message.body as? Bool {
            if let webView = message.webView as? BrowserWebView {
                webView.isEditingWebContent = editing
            }
        }
    }
}

// MARK: - DownloadManagerObserver

extension BrowserWindowController: DownloadManagerObserver {
    func downloadManagerDidAddItem(_ item: DownloadItem) {
        updateDownloadBadge()
    }

    func downloadManagerDidUpdateItem(_ item: DownloadItem) {
        updateDownloadBadge()
    }

    func downloadManagerDidRemoveItem(_ item: DownloadItem) {
        updateDownloadBadge()
    }

    private func updateDownloadBadge() {
        tabSidebar.updateDownloadBadge(hasActive: DownloadManager.shared.hasActiveDownloads(in: downloadScope))
    }
}


// MARK: - Hover card host (TASK-190)

extension BrowserWindowController: TabHoverCardHost {
    var hoverCardParentWindow: NSWindow? { window }

    var hoverCardSidebarRectInWindow: NSRect? {
        guard !sidebarItem.isCollapsed else { return nil }
        let view = tabSidebar.view
        let visible = view.visibleRect
        guard !visible.isEmpty else { return nil }
        return view.convert(visible, to: nil)
    }

    func hoverCardIsOnScreen(_ tab: BrowserTab) -> Bool {
        guard let selected = selectedTab else { return false }
        if selected === tab { return true }
        // A Peek is on screen only while presented, over the selected tab.
        if selected.peekTab === tab { return peekOverlayView != nil }
        guard let space = activeSpace,
              let group = store.splitGroup(containing: selected.id, in: space) else { return false }
        return group.members.contains { $0 === tab }
    }

    func hoverCardThumbnailKey(for tab: BrowserTab) -> UUID? {
        store.thumbnailKey(for: tab)
    }
}
