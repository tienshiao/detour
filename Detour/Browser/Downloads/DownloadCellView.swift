import AppKit
import Combine

class DownloadCellView: NSTableCellView {
    private let filenameLabel = NSTextField(labelWithString: "")
    private let statusLabel = NSTextField(labelWithString: "")
    private let progressBar = NSProgressIndicator()
    private let actionButton = NSButton()
    /// The file-type icon, and the file's drag handle (TASK-418).
    let iconView = DownloadProxyIconView()

    private var subscriptions = Set<AnyCancellable>()
    private weak var currentItem: DownloadItem?
    private var icons: DownloadProxyIconCache?

    var onCancel: (() -> Void)?
    var onReveal: (() -> Void)?
    /// A click on the icon that did not become a drag, with its click count:
    /// the same as a click on the row.
    var onOpen: ((Int) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupViews()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupViews()
    }

    private func setupViews() {
        filenameLabel.font = .systemFont(ofSize: 13, weight: .medium)
        filenameLabel.lineBreakMode = .byTruncatingMiddle
        filenameLabel.translatesAutoresizingMaskIntoConstraints = false

        statusLabel.font = .systemFont(ofSize: 11)
        statusLabel.textColor = .secondaryLabelColor
        statusLabel.lineBreakMode = .byTruncatingTail
        statusLabel.translatesAutoresizingMaskIntoConstraints = false

        progressBar.style = .bar
        progressBar.isIndeterminate = false
        progressBar.minValue = 0
        progressBar.maxValue = 1
        progressBar.translatesAutoresizingMaskIntoConstraints = false

        actionButton.bezelStyle = .inline
        actionButton.isBordered = false
        actionButton.imagePosition = .imageOnly
        actionButton.target = self
        actionButton.action = #selector(actionClicked)
        actionButton.translatesAutoresizingMaskIntoConstraints = false

        iconView.translatesAutoresizingMaskIntoConstraints = false
        iconView.onClick = { [weak self] clickCount in self?.onOpen?(clickCount) }
        iconView.onFileMissing = { [weak self] in
            guard let self, let item = self.currentItem else { return }
            self.icons?.forget(item)
            self.applyIcon(for: item)
        }

        addSubview(iconView)
        addSubview(filenameLabel)
        addSubview(statusLabel)
        addSubview(progressBar)
        addSubview(actionButton)

        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: DownloadProxyIconView.size),
            iconView.heightAnchor.constraint(equalToConstant: DownloadProxyIconView.size),

            filenameLabel.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            filenameLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 8),
            filenameLabel.trailingAnchor.constraint(equalTo: actionButton.leadingAnchor, constant: -4),

            statusLabel.topAnchor.constraint(equalTo: filenameLabel.bottomAnchor, constant: 2),
            statusLabel.leadingAnchor.constraint(equalTo: filenameLabel.leadingAnchor),
            statusLabel.trailingAnchor.constraint(equalTo: actionButton.leadingAnchor, constant: -4),

            progressBar.topAnchor.constraint(equalTo: statusLabel.bottomAnchor, constant: 4),
            progressBar.leadingAnchor.constraint(equalTo: filenameLabel.leadingAnchor),
            progressBar.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            progressBar.heightAnchor.constraint(equalToConstant: 4),

            actionButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            actionButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            actionButton.widthAnchor.constraint(equalToConstant: 24),
            actionButton.heightAnchor.constraint(equalToConstant: 24),
        ])
    }

    /// Shows `item`. Its icon comes from `icons`, at once (a reused cell
    /// must not show the last item's icon until the first update arrives)
    /// and again when the state, name or destination change; the progress
    /// updates below never touch it.
    func configure(with item: DownloadItem, icons: DownloadProxyIconCache) {
        subscriptions.removeAll()
        currentItem = item
        self.icons = icons
        iconView.fileExists = icons.fileExists
        applyIcon(for: item)

        Publishers.CombineLatest3(item.$state, item.$filename, item.$destinationURL)
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self, weak item] _ in
                // `@Published` sends before the property is set; by the time
                // the main run loop delivers this, the item has the new value.
                guard let self, let item, item === self.currentItem else { return }
                self.applyIcon(for: item)
            }
            .store(in: &subscriptions)

        item.$filename
            .receive(on: RunLoop.main)
            .sink { [weak self] name in
                self?.filenameLabel.stringValue = name.isEmpty ? "Downloading…" : name
            }
            .store(in: &subscriptions)

        Publishers.CombineLatest3(item.$state, item.$bytesWritten, item.$totalBytes)
            .receive(on: RunLoop.main)
            .sink { [weak self] state, written, total in
                self?.updateStatus(state: state, bytesWritten: written, totalBytes: total)
            }
            .store(in: &subscriptions)

        item.$fractionCompleted
            .receive(on: RunLoop.main)
            .sink { [weak self] fraction in
                self?.progressBar.doubleValue = fraction
            }
            .store(in: &subscriptions)

        item.$state
            .receive(on: RunLoop.main)
            .sink { [weak self] state in
                self?.updateActionButton(state: state)
                self?.progressBar.isHidden = state != .downloading
            }
            .store(in: &subscriptions)
    }

    private func applyIcon(for item: DownloadItem) {
        guard let icons else { return }
        let (icon, image) = icons.icon(for: item)
        iconView.configure(image: image, dragURL: icon.dragURL, filename: item.filename)
    }

    private func updateStatus(state: DownloadItem.State, bytesWritten: Int64, totalBytes: Int64) {
        switch state {
        case .downloading:
            if totalBytes > 0 {
                let written = ByteCountFormatter.string(fromByteCount: bytesWritten, countStyle: .file)
                let total = ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)
                statusLabel.stringValue = "\(written) / \(total)"
            } else {
                let written = ByteCountFormatter.string(fromByteCount: bytesWritten, countStyle: .file)
                statusLabel.stringValue = "\(written)"
                progressBar.isIndeterminate = true
                progressBar.startAnimation(nil)
            }
        case .completed:
            let size = totalBytes > 0 ? ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file) : ""
            statusLabel.stringValue = size.isEmpty ? "Completed" : "Completed — \(size)"
        case .failed(let message):
            statusLabel.stringValue = "Failed — \(message)"
        case .cancelled:
            statusLabel.stringValue = "Cancelled"
        }
    }

    private func updateActionButton(state: DownloadItem.State) {
        switch state {
        case .downloading:
            actionButton.image = NSImage(systemSymbolName: "xmark.circle", accessibilityDescription: "Cancel")
        case .completed:
            actionButton.image = NSImage(systemSymbolName: "folder", accessibilityDescription: "Reveal in Finder")
        case .failed, .cancelled:
            actionButton.image = NSImage(systemSymbolName: "trash", accessibilityDescription: "Remove")
        }
    }

    @objc private func actionClicked() {
        guard let item = currentItem else { return }
        switch item.state {
        case .downloading:
            onCancel?()
        case .completed:
            onReveal?()
        case .failed, .cancelled:
            onCancel?() // reuse for remove
        }
    }
}
