import AppKit

/// A text the user gives, in a row of Settings: at rest it stands at the trailing edge as a
/// value does, without a box, and a click makes it the text being edited, as a text field
/// in a form of System Settings, with the focus ring around it while it is edited. It is
/// as wide as its text, or as its placeholder while it has none.
final class SettingsValueField: NSTextField {
    /// The least width, so that an empty name can still be clicked.
    private static let minimumWidth: CGFloat = 40

    init(string: String) {
        super.init(frame: .zero)
        stringValue = string
        isEditable = true
        isBordered = false
        drawsBackground = false
        // Drawn only while the field is the one being edited: at rest it has no box.
        focusRingType = .exterior
        font = .systemFont(ofSize: NSFont.systemFontSize)
        textColor = .controlTextColor
        lineBreakMode = .byTruncatingTail
        usesSingleLineMode = true
        // The trailing edge, in either direction of writing.
        alignment = userInterfaceLayoutDirection == .rightToLeft ? .left : .right
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// The text, not the cell's margin beside it, stands at the row's trailing edge.
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets(top: 0, left: 2, bottom: 0, right: 2) }

    override var intrinsicContentSize: NSSize {
        let size = super.intrinsicContentSize
        // The text as it is now, also while it is being typed.
        let shown = currentEditor()?.string ?? stringValue
        let text = shown.isEmpty ? placeholderString ?? "" : shown
        let width = (text as NSString).size(withAttributes: [.font: font ?? .systemFont(ofSize: NSFont.systemFontSize)]).width
        // The cell keeps two points beside its text, and the insertion point needs one.
        return NSSize(width: max(width.rounded(.up) + 6, Self.minimumWidth), height: size.height)
    }
}

/// A value in a row of Settings: its text, not the cell's margin beside it, stands at the
/// row's trailing edge, as a value does in System Settings.
final class SettingsValueLabel: NSTextField {
    override var alignmentRectInsets: NSEdgeInsets { NSEdgeInsets(top: 0, left: 2, bottom: 0, right: 2) }
}
