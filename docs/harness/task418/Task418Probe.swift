// TASK-418 runtime probe. NOT product code: copied into Detour/App/ for a
// harness build only (see docs/harness/task418/README.md), started from
// AppDelegate.applicationDidFinishLaunching when DETOUR_TASK418_PROBE names
// a file. Every 0.25 s it writes, as JSON, what the Downloads popovers show
// (each row's icon: draggable or not, alpha, image, its rect on screen) and
// each browser window's sidebar state, so a run with the screen locked can
// read the rows, and a real-drag run can find the icon to press.
//
// Creating the file <probe path>.open (empty) makes the probe activate Detour
// and open the first browser window's Downloads popover, then delete it: how
// the real-drag runbook reopens the popover after another app came forward.
// <probe path>.reveal does the same for the sidebar's hover reveal.
//
// DETOUR_TASK418_OPEN_POPOVER=1 also opens each browser window's Downloads
// popover once that window lists a download (the endpoint cannot address
// popovers). DETOUR_TASK418_PRIVATE_URL=<url> opens a Private window 3 s
// after launch and loads that URL in it (a download for AC #7; the endpoint
// reaches Private windows only with the user's opt-in).
import AppKit

enum Task418Probe {
    static func startIfRequested() {
        let env = ProcessInfo.processInfo.environment
        guard let path = env["DETOUR_TASK418_PROBE"], !path.isEmpty else { return }
        let opens = env["DETOUR_TASK418_OPEN_POPOVER"] == "1"
        var opened: Set<Int> = []
        if let privateURL = env["DETOUR_TASK418_PRIVATE_URL"].flatMap(URL.init(string:)) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                let controller = BrowserWindowController(incognito: true)
                controller.showWindow(nil)
                controller.newTab(nil)
                (NSApp.delegate as? AppDelegate)?.registerWindowController(controller)
                // A page first: a tab whose first navigation is a download
                // closes (DownloadOpenedTab), and with it this window.
                let page = URL(string: "/", relativeTo: privateURL)!.absoluteURL
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { controller.selectedTab?.load(page) }
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { controller.selectedTab?.load(privateURL) }
            }
        }
        // Main-run-loop timer: its block runs on the main thread.
        Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
            MainActor.assumeIsolated {
                if opens {
                    for window in NSApp.windows {
                        guard let controller = window.windowController as? BrowserWindowController,
                              !opened.contains(window.windowNumber),
                              !DownloadManager.shared.items(in: controller.downloadScope).isEmpty else { continue }
                        opened.insert(window.windowNumber)
                        controller.tabSidebarDidRequestShowDownloads(controller.tabSidebar,
                                                                     sourceButton: controller.tabSidebar.downloadButton)
                    }
                }
                let trigger = path + ".open"
                if FileManager.default.fileExists(atPath: trigger) {
                    try? FileManager.default.removeItem(atPath: trigger)
                    if let controller = NSApp.windows.compactMap({ $0.windowController as? BrowserWindowController })
                        .first(where: { $0.downloadScope == .normal }) {
                        NSApp.activate(ignoringOtherApps: true)
                        controller.window?.makeKeyAndOrderFront(nil)
                        controller.tabSidebarDidRequestShowDownloads(controller.tabSidebar,
                                                                     sourceButton: controller.tabSidebar.downloadButton)
                    }
                }
                // <probe path>.reveal: what the edge strip's tracking area
                // reports on an enter. HID-posted moves do not produce that
                // enter here (2026-12-12), and AC #6 is about what follows
                // the drag, not the enter itself.
                let reveal = path + ".reveal"
                if FileManager.default.fileExists(atPath: reveal) {
                    try? FileManager.default.removeItem(atPath: reveal)
                    if let controller = NSApp.windows.compactMap({ $0.windowController as? BrowserWindowController })
                        .first(where: { $0.downloadScope == .normal }) {
                        controller.sidebarHoverZoneEntered(.edge)
                    }
                }
                write(snapshot(), to: path)
            }
        }
    }

    private static func snapshot() -> [String: Any] {
        var popovers: [[String: Any]] = []
        for window in NSApp.windows {
            guard let content = window.contentView else { continue }
            let views = allViews(in: content.superview ?? content)
            guard views.contains(where: { $0 is DownloadCellView }),
                  let table = views.compactMap({ $0 as? NSTableView }).first else { continue }
            // Every row, including those scrolled out of the 300 pt list
            // (their screen rects are then outside the popover).
            // A row made here for the probe is not kept, so its labels (set
            // a run-loop turn later) stay empty: rows are named by the item
            // the popover lists at that index instead.
            let listed = (window.parent?.windowController as? BrowserWindowController)
                .map { DownloadManager.shared.items(in: $0.downloadScope) } ?? []
            let cells = (0..<table.numberOfRows).compactMap {
                table.view(atColumn: 0, row: $0, makeIfNecessary: true) as? DownloadCellView
            }
            var rows: [[String: Any]] = []
            for (index, cell) in cells.enumerated() {
                let icon = cell.iconView
                let labels = allViews(in: cell).compactMap { $0 as? NSTextField }.map(\.stringValue)
                let inWindow = icon.convert(icon.bounds, to: nil)
                let onScreen = window.convertToScreen(inWindow)
                rows.append([
                    "item": index < listed.count ? listed[index].filename : NSNull(),
                    "itemState": index < listed.count ? listed[index].state.persistenceString : NSNull(),
                    "labels": labels,
                    "dragURL": icon.dragURL?.path ?? NSNull(),
                    "alpha": icon.alphaValue,
                    "hasImage": icon.image != nil,
                    "imageSize": icon.image.map { [$0.size.width, $0.size.height] } ?? [],
                    "imageReps": icon.image?.representations.count ?? 0,
                    "toolTip": icon.toolTip ?? NSNull(),
                    // Cocoa screen coordinates (bottom-left origin of the main screen).
                    "iconScreenRect": [onScreen.minX, onScreen.minY, onScreen.width, onScreen.height],
                    "appearance": cell.effectiveAppearance.name.rawValue,
                ])
            }
            popovers.append([
                "windowNumber": window.windowNumber,
                "parentWindow": window.parent?.windowNumber ?? -1,
                "class": String(describing: type(of: window)),
                "isVisible": window.isVisible,
                "frame": [window.frame.minX, window.frame.minY, window.frame.width, window.frame.height],
                "rows": rows,
            ])
        }
        let windows: [[String: Any]] = NSApp.windows.compactMap { window in
            guard let controller = window.windowController as? BrowserWindowController else { return nil }
            let state = controller.sidebarVisibility
            // The selected page's web view on screen (Cocoa coordinates), to
            // aim a drop at an element (getBoundingClientRect from its top-left).
            let webView = controller.selectedTab?.webView
            let webRect = webView.flatMap { view -> [CGFloat]? in
                guard view.window === window else { return nil }
                let r = window.convertToScreen(view.convert(view.bounds, to: nil))
                return [r.minX, r.minY, r.width, r.height]
            }
            let button = controller.tabSidebar.downloadButton
            let buttonRect = window.convertToScreen(button.convert(button.bounds, to: nil))
            return [
                "webViewScreenRect": webRect ?? [],
                "downloadButtonScreenRect": [buttonRect.minX, buttonRect.minY, buttonRect.width, buttonRect.height],
                "windowNumber": window.windowNumber,
                "scope": "\(controller.downloadScope)",
                "frame": [window.frame.minX, window.frame.minY, window.frame.width, window.frame.height],
                "sidebarCollapsed": controller.sidebarItem.isCollapsed,
                "autoHides": state.autoHides,
                "openedByHover": state.openedByHover,
                "heldOpen": state.heldOpen,
                "hidePending": state.hidePending,
            ]
        }
        let items: [[String: Any]] = DownloadManager.shared.items.map { item in
            ["filename": item.filename, "state": item.state.persistenceString,
             "destination": item.destinationURL?.path ?? NSNull(), "scope": "\(item.scope)"]
        }
        return [
            "time": Date().timeIntervalSince1970,
            "appActive": NSApp.isActive,
            "keyWindow": NSApp.keyWindow?.windowNumber ?? -1,
            "popovers": popovers,
            "browserWindows": windows,
            "items": items,
        ]
    }

    private static func allViews(in root: NSView) -> [NSView] {
        [root] + root.subviews.flatMap { allViews(in: $0) }
    }

    private static func write(_ object: [String: Any], to path: String) {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys])
        else { return }
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}
