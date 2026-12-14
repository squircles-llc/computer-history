import AppKit

extension NSMenuItem {
    private static let setHighlightedImage = NSSelectorFromString("setHighlightedImage:")

    /// Shows a symbol beside the item's title in the accent colour, with the symbol's layers,
    /// and in the colour of the title while the item is highlighted.
    ///
    /// A menu draws a symbol that carries a colour in that colour on the selection too, where
    /// the accent colour cannot be told from the selection. AppKit keeps a second image for a
    /// highlighted item (`highlightedImage`, which is not in the SDK's headers) and draws it
    /// in place of the first; that one is the symbol as a template, which the menu tints as it
    /// tints the title. Where AppKit has no such image, the item shows the template alone.
    func setAccentSymbol(_ symbol: NSImage) {
        if responds(to: Self.setHighlightedImage) {
            image = symbol.adding(.init(hierarchicalColor: .controlAccentColor))
            perform(Self.setHighlightedImage, with: symbol)
        } else {
            image = symbol
        }
        // AppKit hides an item's image unless the item asks for it.
        preferredImageVisibility = .visible
    }
}
