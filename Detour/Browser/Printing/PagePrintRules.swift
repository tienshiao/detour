import Foundation

/// The rules of printing a page (TASK-416): which page File › Print prints,
/// when it can, and what happens to a page's own `window.print()`. Pure, so
/// the window controllers only gather the facts.
enum PagePrintRules {

    /// A page a window shows: a tab, a split pane or a Peek.
    struct Page: Equatable {
        let id: UUID
        /// It has a document to print: its web view has an address. A tab
        /// that never loaded, or one whose web view is asleep, has none.
        let hasDocument: Bool
    }

    /// What Print prints in a browser window: the Peek in front, when one is
    /// up, else the selected tab, which in a split is the focused pane.
    static func menuTarget(selected: Page?, presentedPeek: Page?) -> Page? {
        presentedPeek ?? selected
    }

    /// Print is enabled with a page to print and no sheet on the window (a
    /// print panel already up, or any other sheet AppKit would queue it
    /// behind).
    static func canPrint(_ target: Page?, windowHasSheet: Bool) -> Bool {
        guard let target else { return false }
        return target.hasDocument && !windowHasSheet
    }

    /// Why a page's `window.print()` gets no panel. The call returns at once
    /// and nothing else happens: no tab is selected, no window is brought
    /// forward.
    enum ScriptPrintRefusal: Equatable {
        /// The page is not one this window shows live right now: a
        /// background or unselected tab, or one another window hosts.
        case notShown
        /// The window is hidden, minimized or closing, or Detour is hidden.
        case windowNotVisible
        /// A sheet is already up on the window (another print panel included).
        case sheetUp
        /// The page asked again too soon after its last panel
        /// (`ScriptPrintThrottle`).
        case throttled
    }

    enum ScriptPrintDecision: Equatable {
        case showPanel
        case refuse(ScriptPrintRefusal)
    }

    /// Whether a page's `window.print()` opens the print panel: only for a
    /// page this window shows live (`livePageIDs`: the focused pane, the
    /// other pane of a split, the Peek in front), in a visible window with no
    /// sheet up, when the page is not being throttled.
    static func scriptPrintDecision(callerID: UUID?, livePageIDs: [UUID], windowIsVisible: Bool,
                                    windowHasSheet: Bool, throttleAllows: Bool) -> ScriptPrintDecision {
        guard let callerID, livePageIDs.contains(callerID) else { return .refuse(.notShown) }
        guard windowIsVisible else { return .refuse(.windowNotVisible) }
        guard !windowHasSheet else { return .refuse(.sheetUp) }
        guard throttleAllows else { return .refuse(.throttled) }
        return .showPanel
    }
}

/// Keeps a page from opening print panels in a loop (TASK-416). One panel per
/// page at a time; after a panel the page itself opened closes, its next
/// `window.print()` is refused for a while: 1 s, doubling with each panel that
/// follows the last within `quietPeriod`, up to `maximumDelay`. File › Print
/// is never throttled.
///
/// A "page" is a tab on one site (`PageKey`): a tab that moves to another
/// window keeps its back-off, one that goes to another site starts afresh.
struct ScriptPrintThrottle {
    static let initialDelay: TimeInterval = 1
    static let maximumDelay: TimeInterval = 32
    /// A page that has not opened a panel for this long starts again at
    /// `initialDelay`, and its record is dropped.
    static let quietPeriod: TimeInterval = 60

    struct PageKey: Hashable {
        let tabID: UUID
        /// The host of the page's address ("" for none).
        let site: String

        init(tabID: UUID, url: URL?) {
            self.tabID = tabID
            self.site = url?.host() ?? ""
        }
    }

    private struct Record {
        var lastEnd: TimeInterval
        var streak: Int
        var nextAllowed: TimeInterval
    }

    private var records: [PageKey: Record] = [:]
    private var inFlight: Set<PageKey> = []

    /// Whether `page` may open a panel at `now`.
    func allows(_ page: PageKey, now: TimeInterval) -> Bool {
        if inFlight.contains(page) { return false }
        guard let record = records[page] else { return true }
        return now >= record.nextAllowed
    }

    /// The page's panel opened.
    mutating func panelDidOpen(for page: PageKey) {
        inFlight.insert(page)
    }

    /// The page's panel closed at `now`, printed or cancelled.
    mutating func panelDidClose(for page: PageKey, now: TimeInterval) {
        inFlight.remove(page)
        // Records past their quiet period no longer hold anything back.
        records = records.filter { now - $0.value.lastEnd < Self.quietPeriod }
        var streak = 1
        if let record = records[page] { streak = record.streak + 1 }
        let delay = min(Self.initialDelay * pow(2, Double(streak - 1)), Self.maximumDelay)
        records[page] = Record(lastEnd: now, streak: streak, nextAllowed: now + delay)
    }

    /// How many pages it remembers (tests).
    var recordCount: Int { records.count }
}
