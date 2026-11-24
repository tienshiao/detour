import AppKit

/// A Downloads row's file-type icon, and the drag source for its file
/// (TASK-418): the only part of the row that drags. Like a document window's
/// title-bar proxy icon, dragging it hands the file itself to another app (a
/// Finder folder, Mail, a page's file input), as a copy.
///
/// A press on a draggable icon is tracked here: once the pointer moves
/// `DownloadProxyIcon.dragThreshold` it is a drag, and nothing it does after
/// that clicks; a release before that is a click (`onClick`, which opens the
/// file like a click elsewhere on the row). A press on an icon that does not
/// drag goes up the responder chain to the table, as a press on the row's
/// labels does. The file is looked for again when a drag starts, since it may
/// have been moved or deleted since the row was configured.
final class DownloadProxyIconView: NSView, NSDraggingSource {
    static let size: CGFloat = 32
    /// A non-draggable icon is dimmed, so it does not look like a handle.
    static let disabledAlpha: CGFloat = 0.45

    private enum Press {
        case none
        /// Pressed, not yet moved far enough to drag.
        case pressed(NSEvent)
        /// The press became a drag (whether or not a session started); its
        /// release clicks nothing.
        case dragging
    }

    private let imageView = NSImageView()
    private var press: Press = .none
    private(set) var dragURL: URL?

    /// A press released without dragging, with the release's click count.
    var onClick: ((Int) -> Void)?
    /// A drag started but the file was not there any more.
    var onFileMissing: (() -> Void)?
    var fileExists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
    /// Starts the drag session for `url` from the press; nil starts the real
    /// one. Set by tests, which must not start a session.
    var beginDrag: ((URL, NSEvent) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        imageView.imageScaling = .scaleProportionallyUpOrDown
        imageView.translatesAutoresizingMaskIntoConstraints = false
        addSubview(imageView)
        NSLayoutConstraint.activate([
            imageView.leadingAnchor.constraint(equalTo: leadingAnchor),
            imageView.trailingAnchor.constraint(equalTo: trailingAnchor),
            imageView.topAnchor.constraint(equalTo: topAnchor),
            imageView.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.image)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    var image: NSImage? { imageView.image }

    /// Shows `image`; `dragURL` is the file a drag delivers, nil for an icon
    /// that does not drag.
    func configure(image: NSImage, dragURL: URL?, filename: String) {
        // A press not yet a drag is dropped when the file it would drag
        // changes (or stops dragging), so its release cannot open another
        // row's file. A press that already became a drag is kept: its release
        // must still click nothing, even when the file was found gone and the
        // row reconfigured the icon as not draggable mid-press.
        if case .pressed = press, dragURL == nil || dragURL != self.dragURL { press = .none }
        imageView.image = image
        self.dragURL = dragURL
        alphaValue = dragURL == nil ? Self.disabledAlpha : 1
        toolTip = dragURL == nil ? nil : "Drag to copy \(filename) to another app"
        setAccessibilityLabel(filename.isEmpty ? "File icon" : "\(filename) file icon")
    }

    /// The icon, not the image view inside it, takes every press.
    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        return hit === imageView ? self : hit
    }

    /// A drag can start in a window that is not key, as a title-bar proxy
    /// icon's can.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        dragURL != nil
    }

    // MARK: Press tracking

    override func mouseDown(with event: NSEvent) {
        guard dragURL != nil else {
            press = .none
            super.mouseDown(with: event)
            return
        }
        press = .pressed(event)
    }

    override func mouseDragged(with event: NSEvent) {
        guard case .pressed(let down) = press else {
            if case .none = press { super.mouseDragged(with: event) }
            return
        }
        guard DownloadProxyIcon.isDrag(from: down.locationInWindow, to: event.locationInWindow) else { return }
        press = .dragging
        guard let url = dragURL, fileExists(url) else {
            onFileMissing?()
            return
        }
        if let beginDrag { beginDrag(url, down) } else { beginFileDrag(url, from: down) }
    }

    override func mouseUp(with event: NSEvent) {
        switch press {
        case .none:
            super.mouseUp(with: event)
        case .pressed:
            press = .none
            onClick?(event.clickCount)
        case .dragging:
            // A drag that never got a session (the file was gone) ends here;
            // a session's release is the session's, and ends it below.
            press = .none
        }
    }

    // MARK: NSDraggingSource

    /// The icon a drag session is running from, kept until the session ends.
    /// The popover is transient and its rows are reloaded: the session must
    /// not outlive the view it calls back.
    private static var sourceInFlight: DownloadProxyIconView?

    private func beginFileDrag(_ url: URL, from event: NSEvent) {
        let item = NSDraggingItem(pasteboardWriter: url as NSURL)
        item.setDraggingFrame(bounds, contents: imageView.image)
        Self.sourceInFlight = self
        let session = beginDraggingSession(with: [item], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
    }

    func draggingSession(_ session: NSDraggingSession,
                         sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        DownloadProxyIcon.operationMask(for: context)
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        press = .none
        if Self.sourceInFlight === self { Self.sourceInFlight = nil }
    }
}
