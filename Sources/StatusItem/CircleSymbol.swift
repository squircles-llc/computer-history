import AppKit

/// A source in the menu, like a network in the Wi‑Fi menu. While recording, the circle
/// takes the accent colour and the layers of the symbol take its contrasting foreground.
/// Otherwise both use the menu’s neutral colours.
enum CircleSymbol {
    /// 26 points: the image AppKit holds in an item with a subtitle without making the item
    /// taller.
    static let diameter: CGFloat = 26
    /// The symbol at the menu's text size.
    static let symbolPointSize: CGFloat = 13
    /// The widest a symbol is drawn: as wide as `display` and `keyboard` at the text's size.
    static let maximumSymbolWidth: CGFloat = 19

    /// The symbol keeps its layers in both states.
    static func symbol(named symbolName: String, isOn: Bool) -> NSImage {
        LayeredSymbol.system(symbolName)
            .adding(NSImage.SymbolConfiguration(pointSize: symbolPointSize, weight: .medium))
            .adding(.init(hierarchicalColor: isOn ? AccentContent.color(in: .currentDrawing()) : .secondaryLabelColor))
    }

    /// The image, drawn each time with the colours of the appearance it is drawn in.
    static func image(symbolName: String, isOn: Bool) -> NSImage {
        let size = NSSize(width: diameter, height: diameter)
        let image = NSImage(size: size, flipped: false) { bounds in
            (isOn ? NSColor.controlAccentColor : NSColor.secondarySystemFill).setFill()
            NSBezierPath(ovalIn: bounds).fill()
            let symbol = symbol(named: symbolName, isOn: isOn)
            guard symbol.size.width > 0 else { return true }
            // A wide symbol (a laptop and a phone) is made smaller to stand inside the circle with
            // the room a symbol at the text's size leaves.
            let scale = min(1, maximumSymbolWidth / symbol.size.width)
            let size = NSSize(width: symbol.size.width * scale, height: symbol.size.height * scale)
            let origin = NSPoint(x: (bounds.width - size.width) / 2, y: (bounds.height - size.height) / 2)
            symbol.draw(in: NSRect(origin: origin, size: size))
            return true
        }
        image.isTemplate = false
        return image
    }
}
