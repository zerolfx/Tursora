import AppKit

/// One collapsible "Title:" block. Explicit choices are shared across Info,
/// Summary and Inspector; constructing a section does not create a preference.
final class InfoSection: NSStackView {
    let key: String
    let content: NSView
    let chevron = NSImageView()
    private let defaults: UserDefaults
    var onToggle: (() -> Void)?

    static func explicitPreferenceKey(for key: String) -> String {
        "InfoSection.ExplicitExpanded.v2.\(key)"
    }

    /// The observed Finder baseline on the owner's Mac, not a claim about
    /// factory defaults. Evidence and the legacy migration are recorded in
    /// docs/research/info-disclosures.md.
    static func defaultExpanded(for key: String) -> Bool {
        key == "general" || key == "preview"
    }

    static func initialExpansion(for key: String, defaults: UserDefaults = AppDefaults.shared) -> Bool {
        if let explicit = defaults.object(forKey: explicitPreferenceKey(for: key)) as? Bool { return explicit }
        // Older versions wrote true merely by constructing every section. A
        // stored false reflects a collapse, while true is ambiguous and adopts
        // the new baseline until the user makes a new explicit choice.
        if defaults.object(forKey: "InfoSection.\(key)") as? Bool == false { return false }
        return defaultExpanded(for: key)
    }

    var isExpanded: Bool = true {
        didSet {
            applyExpansion()
            defaults.set(isExpanded, forKey: Self.explicitPreferenceKey(for: key))
        }
    }

    /// Also called from init: property observers do not run there.
    private func applyExpansion() {
        content.isHidden = !isExpanded
        chevron.image = NSImage(systemSymbolName: isExpanded ? "chevron.down" : "chevron.right", accessibilityDescription: nil)
    }

    init(key: String, title: String, content: NSView, defaults: UserDefaults = AppDefaults.shared) {
        self.key = key
        self.content = content
        self.defaults = defaults
        super.init(frame: .zero)
        orientation = .vertical
        alignment = .leading
        spacing = 6
        detachesHiddenViews = true
        edgeInsets = NSEdgeInsets(top: 8, left: 16, bottom: 10, right: 16)

        let titleLabel = NSTextField.heading(title)
        chevron.symbolConfiguration = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        chevron.contentTintColor = .secondaryLabelColor
        let header = NSStackView(views: [titleLabel, chevron])
        header.orientation = .horizontal
        header.distribution = .fill
        // The title takes the spare width, so that the chevron stays at the right edge.
        titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        chevron.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        header.addGestureRecognizer(NSClickGestureRecognizer(target: self, action: #selector(toggle)))
        addArrangedSubview(header)
        addArrangedSubview(content)
        for row in [header, content] {
            row.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: edgeInsets.left),
                row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -edgeInsets.right),
            ])
        }
        isExpanded = Self.initialExpansion(for: key, defaults: defaults)
        applyExpansion()
    }
    required init?(coder: NSCoder) { fatalError() }

    @objc func toggle() {
        isExpanded.toggle()
        onToggle?()
    }
}
