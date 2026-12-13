import AppKit

/// Why screen recording stopped briefly, or why the picture opened from
/// search was found. On the same glass as the controls over the recording.
final class PictureLabel: NSView {
    /// What the label says.
    struct Content: Equatable {
        let symbolName: String
        let text: String
    }

    private let glass = NSGlassEffectView()
    private let symbolView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    /// What the label says, `nil` while it is hidden.
    private(set) var shown: Content?

    private enum Metrics {
        static let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        static let spacing: CGFloat = 6
        static let horizontalInset: CGFloat = 14
        static let verticalInset: CGFloat = 7
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        symbolView.symbolConfiguration = .init(pointSize: Metrics.font.pointSize, weight: .regular)
        symbolView.contentTintColor = .secondaryLabelColor
        titleLabel.font = Metrics.font
        titleLabel.textColor = .labelColor
        let line = NSStackView(views: [symbolView, titleLabel])
        line.orientation = .horizontal
        line.alignment = .firstBaseline
        line.spacing = Metrics.spacing
        line.translatesAutoresizingMaskIntoConstraints = false
        // The glass's content view holds a wrapper, which the line is placed in.
        let content = NSView()
        content.addSubview(line)
        NSLayoutConstraint.activate([
            line.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: Metrics.horizontalInset),
            line.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -Metrics.horizontalInset),
            line.topAnchor.constraint(equalTo: content.topAnchor, constant: Metrics.verticalInset),
            line.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -Metrics.verticalInset),
        ])
        glass.contentView = content
        glass.translatesAutoresizingMaskIntoConstraints = false
        addSubview(glass)
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: leadingAnchor),
            glass.trailingAnchor.constraint(equalTo: trailingAnchor),
            glass.topAnchor.constraint(equalTo: topAnchor),
            glass.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        // VoiceOver reads the label as one text, not its parts one by one.
        for part in [symbolView, titleLabel] { part.setAccessibilityElement(false) }
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // Scenery: presses and scrolls belong to the overlay under it.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func layout() {
        super.layout()
        // A capsule, as the controls beside it are.
        glass.cornerRadius = bounds.height / 2
    }

    /// Shows what the label says, or hides it when `nil`. It is changed only when what it says
    /// changes, so that it can follow the timeline at every refresh of the display.
    func show(_ content: Content?) {
        guard let content else {
            shown = nil
            isHidden = true
            return
        }
        if shown != content {
            shown = content
            symbolView.image = NSImage(systemSymbolName: content.symbolName, accessibilityDescription: nil)
            titleLabel.stringValue = content.text
            setAccessibilityLabel(content.text)
        }
        isHidden = false
    }
}
