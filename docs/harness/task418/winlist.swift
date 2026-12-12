// TASK-418: on-screen windows as JSON (owner, pid, title, number, bounds in
// CG and Cocoa coordinates), front to back. Window titles need Screen
// Recording for other apps' windows.
// `winlist screen` prints the main screen's visible frame (Cocoa).
// build: swiftc -O -o "$S/winlist" winlist.swift -framework AppKit
import AppKit

let mainHeight = NSScreen.screens[0].frame.height
// `winlist hit x y`: the window a click at that Cocoa point would reach, as
// the window server hit-tests it (see drag.swift's windowAt), as JSON.
let args = Array(CommandLine.arguments.dropFirst())
if args.count == 3, args[0] == "hit", let x = Double(args[1]), let y = Double(args[2]) {
    _ = NSApplication.shared
    let number = NSWindow.windowNumber(at: NSPoint(x: x, y: y), belowWindowWithWindowNumber: 0)
    let info = (CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(max(number, 0))) as? [[String: Any]])?.first
    let out: [String: Any] = number > 0 && info != nil
        ? ["owner": info?[kCGWindowOwnerName as String] as? String ?? "", "pid": info?[kCGWindowOwnerPID as String] as? Int ?? -1,
           "number": number, "layer": info?[kCGWindowLayer as String] as? Int ?? 0]
        : [:]
    print(String(data: try! JSONSerialization.data(withJSONObject: out), encoding: .utf8)!)
    exit(0)
}
if CommandLine.arguments.dropFirst().first == "screen" {
    let f = NSScreen.screens[0].visibleFrame
    print("[\(f.minX), \(f.minY), \(f.width), \(f.height)]")
    exit(0)
}
let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
    as? [[String: Any]] ?? []
let out: [[String: Any]] = list.compactMap { info in
    guard let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
          let b = CGRect(dictionaryRepresentation: boundsDict) else { return nil }
    return [
        "owner": info[kCGWindowOwnerName as String] as? String ?? "",
        "pid": info[kCGWindowOwnerPID as String] as? Int ?? -1,
        "name": info[kCGWindowName as String] as? String ?? "",
        "number": info[kCGWindowNumber as String] as? Int ?? -1,
        "layer": info[kCGWindowLayer as String] as? Int ?? 0,
        "cg": [b.minX, b.minY, b.width, b.height],
        "cocoa": [b.minX, mainHeight - b.maxY, b.width, b.height],
    ]
}
let data = try! JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted])
print(String(data: data, encoding: .utf8)!)
