// TASK-418 drag driver: a real (HID-posted) left-button drag from one screen
// point to another, refusing to press or release anywhere but where it is
// told. MOVES THE USER'S POINTER: run only with the screen unlocked and the
// user aware.
//
// build: swiftc -O -o "$S/drag" drag.swift -framework AppKit
// usage: drag <fromX> <fromY> <toX> <toY> <pressPID> <dropOwner> [hoverSeconds]
//        drag move <x> <y>        (pointer move only)
//   A drag whose two points are the same is a click.
//   TASK418_DRY_RUN=1: hit-check and print, post nothing.
//   points in Cocoa screen coordinates (bottom-left of the main screen, what
//   the probe's iconScreenRect and NSWindow frames use); pressPID must own the
//   window under the press point; dropOwner (a PID or an owner name such as
//   "Finder") the window under the release point.
// It also refuses points left of x = 62 (the Dock). Exit 0 when released over
// the target; 3 when it refused before pressing; 4 when the target was gone at
// release time (it then cancels by going back to the press point to release).
import AppKit
import CoreGraphics

// A window-server connection, which NSWindow.windowNumber(at:) needs (it
// answers 0 without one).
_ = NSApplication.shared

let a = CommandLine.arguments
// `drag move x y`: only moves the pointer there (no button), Cocoa coordinates.
let dryRun = ProcessInfo.processInfo.environment["TASK418_DRY_RUN"] == "1"
if a.count == 4, a[1] == "move", let x = Double(a[2]), let y = Double(a[3]) {
    guard x >= 62 else { print("REFUSED: left of x=62 (the Dock)"); exit(3) }
    if dryRun { print("DRY RUN: would move to \(x),\(y)"); exit(0) }
    let p = CGPoint(x: x, y: NSScreen.screens[0].frame.height - y)
    CGEvent(mouseEventSource: CGEventSource(stateID: .hidSystemState), mouseType: .mouseMoved,
            mouseCursorPosition: p, mouseButton: .left)?.post(tap: .cghidEventTap)
    exit(0)
}
guard a.count >= 7, let fx = Double(a[1]), let fy = Double(a[2]), let tx = Double(a[3]), let ty = Double(a[4]),
      let pressPID = Int32(a[5]) else {
    FileHandle.standardError.write("usage: drag fromX fromY toX toY pressPID dropOwner [hoverSeconds]\n".data(using: .utf8)!)
    exit(2)
}
let dropOwner = a[6]
let hover = a.count > 7 ? Double(a[7]) ?? 0.6 : 0.6
let mainHeight = NSScreen.screens[0].frame.height

/// Cocoa (bottom-left) to CG global (top-left).
func cg(_ x: Double, _ y: Double) -> CGPoint { CGPoint(x: x, y: mainHeight - y) }

/// The window a click at `point` (CG coordinates) would reach, as the window
/// server hit-tests it (`NSWindow.windowNumber(at:)`), not the frontmost
/// window whose bounds contain the point: on macOS 26 the Dock's window spans
/// the whole display at the Dock level but takes clicks only where the Dock
/// is drawn, and a bounds test called every point "over the Dock"
/// (2026-12-12). Windows above the normal levels (menu bar, overlays) are
/// still refused by the caller's pid/owner checks.
func windowAt(_ point: CGPoint) -> (pid: Int32, owner: String, name: String, number: Int)? {
    let number = NSWindow.windowNumber(at: NSPoint(x: point.x, y: mainHeight - point.y), belowWindowWithWindowNumber: 0)
    guard number > 0, let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(number))
            as? [[String: Any]], let info = list.first else { return nil }
    return (info[kCGWindowOwnerPID as String] as? Int32 ?? -1, info[kCGWindowOwnerName as String] as? String ?? "",
            info[kCGWindowName as String] as? String ?? "", info[kCGWindowNumber as String] as? Int ?? -1)
}

func matchesDrop(_ w: (pid: Int32, owner: String, name: String, number: Int)?) -> Bool {
    guard let w else { return false }
    if let pid = Int32(dropOwner) { return w.pid == pid }
    return w.owner == dropOwner
}

func describe(_ w: (pid: Int32, owner: String, name: String, number: Int)?) -> String {
    w.map { "\($0.owner)[\($0.pid)] '\($0.name)' #\($0.number)" } ?? "nothing"
}

let from = cg(fx, fy), to = cg(tx, ty)
guard fx >= 62, tx >= 62 else { print("REFUSED: a point left of x=62 (the Dock)"); exit(3) }
if ProcessInfo.processInfo.environment["TASK418_DEBUG"] == "1",
   let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] {
    for info in list {
        guard let d = info[kCGWindowBounds as String] as? NSDictionary, let b = CGRect(dictionaryRepresentation: d),
              b.contains(from) else { continue }
        print("  at press:", info[kCGWindowOwnerName as String] ?? "", "layer", info[kCGWindowLayer as String] ?? "",
              "alpha", info[kCGWindowAlpha as String] ?? "", b)
    }
}
let atPress = windowAt(from), atDrop = windowAt(to)
print("press over \(describe(atPress)); release over \(describe(atDrop))")
guard atPress?.pid == pressPID else { print("REFUSED: the press point is not over pid \(pressPID)"); exit(3) }
guard matchesDrop(atDrop) else { print("REFUSED: the release point is not over \(dropOwner)"); exit(3) }
if dryRun { print("DRY RUN: checks passed, nothing posted"); exit(0) }

let source = CGEventSource(stateID: .hidSystemState)
func post(_ type: CGEventType, _ p: CGPoint) {
    CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: .left)?
        .post(tap: .cghidEventTap)
}
post(.mouseMoved, from)
usleep(250_000)
post(.leftMouseDown, from)
usleep(120_000)
let steps = 30
for i in 1...steps {
    let t = Double(i) / Double(steps)
    post(.leftMouseDragged, CGPoint(x: from.x + (to.x - from.x) * t, y: from.y + (to.y - from.y) * t))
    usleep(20_000)
}
// Wiggle over the target so it sees updates, then check it is still there.
for dx in [2.0, -2.0, 0.0] {
    post(.leftMouseDragged, CGPoint(x: to.x + dx, y: to.y))
    usleep(UInt32(hover / 3 * 1_000_000))
}
let atRelease = windowAt(to)
if !matchesDrop(atRelease) {
    print("TARGET GONE at release (now \(describe(atRelease))): cancelling at the press point")
    for i in 1...steps {
        let t = Double(i) / Double(steps)
        post(.leftMouseDragged, CGPoint(x: to.x + (from.x - to.x) * t, y: to.y + (from.y - to.y) * t))
        usleep(10_000)
    }
    post(.leftMouseUp, from)
    exit(4)
}
post(.leftMouseUp, to)
usleep(300_000)
print("RELEASED over \(describe(atRelease))")
