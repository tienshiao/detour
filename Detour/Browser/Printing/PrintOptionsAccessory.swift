import AppKit

/// Detour's own section of the print panel (TASK-416): "Print headers and
/// footers", as Safari offers it.
///
/// AppKit's `headerAndFooter` print setting is off by default, and the stock
/// panel has no control for it; without this section the page title and
/// address `PagePrinter` draws in the header and footer never reached paper.
/// The choice is remembered for the next print, and starts on, as in Safari.
///
/// The panel hands every accessory the operation's `NSPrintInfo` as its
/// `representedObject`; the checkbox reads and writes that object's
/// `headerAndFooter`, and the panel redraws its preview when
/// `printsHeadersAndFooters` changes (`keyPathsForValuesAffectingPreview`).
final class PrintOptionsAccessory: NSViewController, NSPrintPanelAccessorizing {

    static let headersAndFootersDefaultsKey = "PrintHeadersAndFooters"

    /// Where the choice is kept: the data directory's defaults, so an
    /// isolated run or the test host never writes the production domain.
    static var defaults: UserDefaults = UserDefaultsScope.defaults

    /// The remembered choice; on until someone turns it off.
    static var printsHeadersAndFootersPreference: Bool {
        get { defaults.object(forKey: headersAndFootersDefaultsKey) as? Bool ?? true }
        set { defaults.set(newValue, forKey: headersAndFootersDefaultsKey) }
    }

    private lazy var checkbox = NSButton(checkboxWithTitle: "Print headers and footers",
                                         target: self, action: #selector(checkboxChanged(_:)))

    override var representedObject: Any? {
        didSet { syncCheckbox() }
    }

    private var printInfo: NSPrintInfo? { representedObject as? NSPrintInfo }

    /// Whether the operation's print info has headers and footers on. Setting
    /// it also remembers the choice for the next print.
    @objc dynamic var printsHeadersAndFooters: Bool {
        get { (printInfo?.dictionary()[NSPrintInfo.AttributeKey.headerAndFooter] as? Bool) ?? false }
        set {
            printInfo?.dictionary()[NSPrintInfo.AttributeKey.headerAndFooter] = newValue
            Self.printsHeadersAndFootersPreference = newValue
            syncCheckbox()
        }
    }

    @objc class func keyPathsForValuesAffectingPrintsHeadersAndFooters() -> Set<String> {
        ["representedObject"]
    }

    @objc class func keyPathsForValuesAffectingLocalizedSummaryItems() -> Set<String> {
        ["printsHeadersAndFooters"]
    }

    override func loadView() {
        let container = NSView()
        checkbox.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(checkbox)
        NSLayoutConstraint.activate([
            checkbox.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 20),
            checkbox.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -20),
            checkbox.topAnchor.constraint(equalTo: container.topAnchor, constant: 12),
            checkbox.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -12),
        ])
        // The panel sizes the section's group from the view's frame, not from
        // its constraints: a view left at a zero frame got a group too short
        // for the checkbox, which then spilled over its edge.
        let size = container.fittingSize
        container.frame = NSRect(origin: .zero, size: size)
        preferredContentSize = size
        view = container
        syncCheckbox()
    }

    @objc private func checkboxChanged(_ sender: NSButton) {
        printsHeadersAndFooters = sender.state == .on
    }

    private func syncCheckbox() {
        checkbox.state = printsHeadersAndFooters ? .on : .off
    }

    // MARK: - NSPrintPanelAccessorizing

    func localizedSummaryItems() -> [[NSPrintPanel.AccessorySummaryKey: String]] {
        [[.itemName: "Headers and Footers", .itemDescription: printsHeadersAndFooters ? "On" : "Off"]]
    }

    func keyPathsForValuesAffectingPreview() -> Set<String> {
        ["printsHeadersAndFooters"]
    }
}
