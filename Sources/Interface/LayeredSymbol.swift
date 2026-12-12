import AppKit

/// Symbols drawn with their layers: the system's hierarchical rendering, each layer at its own
/// opacity of the tint of where the symbol is shown (a menu's text colour, white on its
/// selection, a button's content colour).
///
/// A symbol image's own rendering is the symbol's default, which for most symbols, the app's
/// own among them, is monochrome: every layer at full opacity, one solid shape. So a symbol
/// whose design has layers is always made here, and configured further only by `adding(_:)`,
/// which keeps its rendering: `withSymbolConfiguration(_:)` replaces an image's configuration,
/// so a size given that way alone drops the hierarchical rendering.
enum LayeredSymbol {
    /// A system symbol with its layers.
    static func system(_ name: String) -> NSImage {
        layered(NSImage(systemSymbolName: name, accessibilityDescription: nil) ?? NSImage())
    }

    /// A symbol of the app's asset catalog with its layers.
    static func catalog(_ name: String) -> NSImage {
        // A copy, as the catalog gives one shared image by its name.
        layered((NSImage(named: name)?.copy() as? NSImage) ?? NSImage())
    }

    private static func layered(_ symbol: NSImage) -> NSImage {
        symbol.adding(.preferringHierarchical())
    }
}

extension NSImage {
    /// The symbol with `configuration` combined with its own, never in place of it: a size or
    /// a weight added to a layered symbol keeps its rendering. An image that is not a symbol is
    /// returned as it is.
    func adding(_ configuration: NSImage.SymbolConfiguration) -> NSImage {
        withSymbolConfiguration(symbolConfiguration.applying(configuration)) ?? self
    }
}
