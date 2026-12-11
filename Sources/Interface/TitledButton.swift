import AppKit

/// A button that shows a title beside a symbol, and is called by its title alone. AppKit
/// calls a button by the description of its image, and gives a symbol without one a
/// description of its own ("go down" for a chevron), which is then read out beside the title.
final class TitledButton: NSButton {
    override func accessibilityLabel() -> String? { title }
}
