import AppKit
import UniformTypeIdentifiers

/// What a Downloads popover row's file-type icon (its "proxy icon") shows, and
/// which file, if any, dragging it delivers (TASK-418).
///
/// Only a completed download whose file is still on disk drags. A download in
/// flight already has its partial file at its destination, so the state is
/// checked before the disk. A failed or cancelled one may have left a partial
/// file there too; it does not drag either. Such a row still shows the icon of
/// its type, from the file name, and a generic document when the name says
/// nothing (no extension, or one no app declares).
struct DownloadProxyIcon: Equatable {
    enum Image: Hashable {
        /// Finder's icon for the file on disk (a document's own icon or
        /// thumbnail-free type icon, an app's icon, a folder's).
        case file(URL)
        /// The icon of the type the file name's extension declares.
        case type(UTType)
        /// The system's generic document icon.
        case genericDocument
    }

    let image: Image
    /// The file a drag of the icon delivers; nil when the icon does not drag.
    let dragURL: URL?

    var isDraggable: Bool { dragURL != nil }

    /// The icon for a download in `state`, named `filename`, saved at
    /// `destinationURL`. `fileExists` is asked only for a completed download
    /// with a destination.
    static func resolve(state: DownloadItem.State, filename: String, destinationURL: URL?,
                        fileExists: (URL) -> Bool) -> DownloadProxyIcon {
        let destination = destinationURL.flatMap { $0.isFileURL && !$0.path.isEmpty ? $0 : nil }
        if state == .completed, let destination, fileExists(destination) {
            return DownloadProxyIcon(image: .file(destination), dragURL: destination)
        }
        let name = filename.isEmpty ? destination?.lastPathComponent ?? "" : filename
        return DownloadProxyIcon(image: typeImage(forFileNamed: name), dragURL: nil)
    }

    /// The type icon for a file named `name`, or the generic document icon.
    /// `UTType(filenameExtension:)` answers an extension nobody declares with
    /// a dynamic type rather than nil; that counts as unknown.
    static func typeImage(forFileNamed name: String) -> Image {
        let ext = (name as NSString).pathExtension
        guard !ext.isEmpty, let type = UTType(filenameExtension: ext), !type.isDynamic else {
            return .genericDocument
        }
        return .type(type)
    }

    /// How far (in points) the pointer moves, pressed on the icon, before the
    /// press is a drag rather than a click.
    static let dragThreshold: CGFloat = 3

    /// Whether a press at `start` that has moved to `current` (same
    /// coordinate space) is a drag.
    static func isDrag(from start: NSPoint, to current: NSPoint) -> Bool {
        hypot(current.x - start.x, current.y - start.y) >= dragThreshold
    }

    /// What the drag lets a destination do with the file: copy it, in another
    /// app (a Finder drop makes a copy, the original stays in Downloads, so
    /// the row keeps opening and revealing it) and in Detour (a page's file
    /// input). Never move, link or delete.
    static func operationMask(for context: NSDraggingContext) -> NSDragOperation {
        .copy
    }
}

/// When a click on a Downloads row opens its file (TASK-418). Opening is the
/// table's click action, sent on release; it used to run from
/// `tableView(_:shouldSelectRow:)`, on the press, so a press that went on to
/// drag would have opened the file too. A double-click opens once: its second
/// release (click count 2) opens nothing.
enum DownloadRowClick {
    static func fileToOpen(state: DownloadItem.State, destinationURL: URL?, clickCount: Int) -> URL? {
        guard clickCount <= 1, state == .completed, let destinationURL else { return nil }
        return destinationURL
    }
}

/// What the Downloads popover does to files, injected so tests never open
/// files or Finder windows on the machine running them.
struct DownloadFileActions {
    var open: (URL) -> Void
    var reveal: (URL) -> Void
    var fileExists: (URL) -> Bool
    var image: (DownloadProxyIcon.Image) -> NSImage

    static var live: DownloadFileActions {
        DownloadFileActions(
            open: { NSWorkspace.shared.open($0) },
            reveal: { NSWorkspace.shared.activateFileViewerSelecting([$0]) },
            fileExists: { FileManager.default.fileExists(atPath: $0.path) },
            image: { image in
                switch image {
                case .file(let url): NSWorkspace.shared.icon(forFile: url.path)
                case .type(let type): NSWorkspace.shared.icon(for: type)
                case .genericDocument: NSWorkspace.shared.icon(for: .data)
                }
            })
    }
}

/// The popover's resolved icons, one per download, kept while what they
/// depend on (state, name, destination) is unchanged. A row is configured
/// again on every reload of the list, and the cell's progress updates never
/// come here, so the disk (the file-exists check, Finder's icon) is read once
/// per change of state rather than per reload or per progress tick. The
/// cache lives as long as its popover, which is made per click, so reopening
/// the popover looks again.
final class DownloadProxyIconCache {
    private struct Key: Equatable {
        let state: DownloadItem.State
        let filename: String
        let destinationURL: URL?
    }

    private struct Entry {
        let key: Key
        let icon: DownloadProxyIcon
        let image: NSImage
    }

    private let actions: DownloadFileActions
    private var entries: [UUID: Entry] = [:]

    init(actions: DownloadFileActions) {
        self.actions = actions
    }

    /// The disk check the rows' icons repeat when a drag starts.
    var fileExists: (URL) -> Bool { actions.fileExists }

    func icon(for item: DownloadItem) -> (icon: DownloadProxyIcon, image: NSImage) {
        let key = Key(state: item.state, filename: item.filename, destinationURL: item.destinationURL)
        if let entry = entries[item.id], entry.key == key { return (entry.icon, entry.image) }
        let icon = DownloadProxyIcon.resolve(state: key.state, filename: key.filename,
                                             destinationURL: key.destinationURL, fileExists: actions.fileExists)
        let image = actions.image(icon.image)
        entries[item.id] = Entry(key: key, icon: icon, image: image)
        return (icon, image)
    }

    /// Forgets `item`'s icon, so the next lookup reads the disk again (its
    /// file was found gone when a drag started).
    func forget(_ item: DownloadItem) {
        entries[item.id] = nil
    }
}
