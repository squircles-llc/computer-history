import AppKit

/// The label on the picture: a symbol, a line and a note in the secondary colour. While the
/// timeline shows a stretch in which the screen was not recorded, too short to be a pause, the
/// picture there is the last one taken before it, and the label says why nothing newer was
/// taken and when the picture was ("Recording paused", then "Picture from 8:18:03 AM"), in the
/// words and the form of the first line of the moment's info. At the moment of a search result
/// that was opened, it says why the result was found where the picture does not show it
/// ("Speech"). It stands on regular glass, as the controls do, and takes the light or dark side
/// of the picture behind it from its owner.
final class PictureLabel: NSView {
    /// What the label says.
    struct Content: Equatable {
        let symbolName: String
        let text: String
        /// Said after the text in the secondary colour.
        var note: String?
    }

    private let glass = NSGlassEffectView()
    private let symbolView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let noteLabel = NSTextField(labelWithString: "")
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
        noteLabel.font = Metrics.font
        noteLabel.textColor = .secondaryLabelColor
        let line = NSStackView(views: [symbolView, titleLabel, noteLabel])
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
        for part in [symbolView, titleLabel, noteLabel] { part.setAccessibilityElement(false) }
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
            noteLabel.stringValue = content.note ?? ""
            noteLabel.isHidden = content.note == nil
            setAccessibilityLabel([content.text, content.note].compactMap { $0 }.joined(separator: ", "))
        }
        isHidden = false
    }
}
