// TASK-418: on-screen windows as JSON (owner, pid, title, number, bounds in
// CG and Cocoa coordinates), front to back. Window titles need Screen
// Recording for other apps' windows.
// build: swiftc -O -o "$S/winlist" winlist.swift -framework AppKit
import AppKit

let mainHeight = NSScreen.screens[0].frame.height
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
