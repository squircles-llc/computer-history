import AppKit

extension NSButton {
    /// A system glass button, the style of the controls that float over the timeline.
    /// - Parameters:
    ///   - symbol: A system symbol by its name, or `LayeredSymbol`'s image for one drawn with
    ///     its layers.
    ///   - label: The accessibility label, required for buttons that show only a symbol.
    static func glass(
        title: String = "", symbol: NSImage? = nil, label: String? = nil, shape: NSControl.BorderShape = .capsule,
        target: AnyObject?, action: Selector?
    ) -> Self {
        let button = Self(title: title, target: target, action: action)
        button.bezelStyle = .glass
        button.borderShape = shape
        button.controlSize = .large
        button.translatesAutoresizingMaskIntoConstraints = false
        if let symbol {
            button.image = symbol
            button.imagePosition = title.isEmpty ? .imageOnly : .imageLeading
        }
        if let label {
            button.setAccessibilityLabel(label)
            // A button with no title of its own says what it is in a help tag, as the
            // system's toolbar buttons do.
            if title.isEmpty { button.toolTip = label }
        }
        if title.isEmpty {
            // Icon-only buttons are as wide as the system makes them tall.
            button.widthAnchor.constraint(equalTo: button.heightAnchor).isActive = true
        }
        return button
    }
}
