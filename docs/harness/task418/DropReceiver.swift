// TASK-418 throwaway drop receiver: a window that takes file drops and logs,
// one JSON line per event, what it was offered and what it got.
//
// build: swiftc -O -o "$S/DropReceiver" DropReceiver.swift -framework AppKit
// run:   "$S/DropReceiver" <log file> [x y w h]   (Cocoa screen frame; default 600 300 360 240)
import AppKit

let args = CommandLine.arguments
let logPath = args.count > 1 ? args[1] : "/dev/stdout"
let frame = args.count > 5
    ? NSRect(x: Double(args[2])!, y: Double(args[3])!, width: Double(args[4])!, height: Double(args[5])!)
    : NSRect(x: 600, y: 300, width: 360, height: 240)

func log(_ object: [String: Any]) {
    var line = object
    line["time"] = Date().timeIntervalSince1970
    guard let data = try? JSONSerialization.data(withJSONObject: line, options: [.sortedKeys]),
          let text = String(data: data, encoding: .utf8) else { return }
    if let handle = FileHandle(forWritingAtPath: logPath) {
        handle.seekToEndOfFile()
        handle.write((text + "\n").data(using: .utf8)!)
        handle.closeFile()
    } else {
        FileManager.default.createFile(atPath: logPath, contents: (text + "\n").data(using: .utf8))
    }
}

func names(_ op: NSDragOperation) -> [String] {
    var out: [String] = []
    if op.contains(.copy) { out.append("copy") }
    if op.contains(.link) { out.append("link") }
    if op.contains(.generic) { out.append("generic") }
    if op.contains(.private) { out.append("private") }
    if op.contains(.move) { out.append("move") }
    if op.contains(.delete) { out.append("delete") }
    return out
}

final class DropView: NSView {
    let label = NSTextField(labelWithString: "Drop a file here")

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL])
        label.frame = bounds.insetBy(dx: 12, dy: 12)
        label.autoresizingMask = [.width, .height]
        label.maximumNumberOfLines = 0
        addSubview(label)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        log(["event": "entered", "sourceMask": names(sender.draggingSourceOperationMask),
             "types": sender.draggingPasteboard.types?.map(\.rawValue) ?? []])
        return sender.draggingSourceOperationMask.contains(.copy) ? .copy : []
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        sender.draggingSourceOperationMask.contains(.copy) ? .copy : []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self],
                                                         options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        let files: [[String: Any]] = urls.map { url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1
            let head = (try? FileHandle(forReadingFrom: url).readData(ofLength: 8)).map { String(decoding: $0, as: UTF8.self) }
            return ["path": url.path, "name": url.lastPathComponent, "size": size, "head": head ?? NSNull()]
        }
        log(["event": "drop", "sourceMask": names(sender.draggingSourceOperationMask), "files": files])
        label.stringValue = files.map { "\($0["name"]!) \($0["size"]!)" }.joined(separator: "\n")
        return !urls.isEmpty
    }
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
window.title = "TASK-418 Drop Receiver"
window.contentView = DropView(frame: NSRect(origin: .zero, size: frame.size))
window.orderFrontRegardless()
log(["event": "ready", "pid": ProcessInfo.processInfo.processIdentifier, "windowNumber": window.windowNumber,
     "frame": [frame.minX, frame.minY, frame.width, frame.height]])
app.run()
