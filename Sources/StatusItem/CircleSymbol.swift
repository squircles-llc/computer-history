import AppKit

/// A symbol in a filled circle, the image of a menu row that is turned on and off by choosing
/// it, as Control Center draws its toggles and the networks of its Wi‑Fi menu: while on, the
/// circle is white and the symbol has the accent colour; while off, the circle has the
/// system's translucent fill for small shapes and the symbol has the label colour. The symbol
/// is drawn with its layers, each at its own opacity of that colour (`LayeredSymbol`), as
/// Control Center draws its modules' symbols.
enum CircleSymbol {
    /// 26 points: the image AppKit holds in an item with a subtitle without making the item
    /// taller.
    static let diameter: CGFloat = 26
    /// The symbol at the menu's text size.
    static let symbolPointSize: CGFloat = 13
    /// The widest a symbol is drawn: as wide as `display` and `keyboard` at the text's size.
    static let maximumSymbolWidth: CGFloat = 19

    /// The symbol in the circle: its layers at their opacities of the accent colour while on,
    /// of the label colour while off.
    static func symbol(named symbolName: String, isOn: Bool) -> NSImage {
        LayeredSymbol.system(symbolName)
            .adding(NSImage.SymbolConfiguration(pointSize: symbolPointSize, weight: .regular))
            .adding(.init(hierarchicalColor: isOn ? .controlAccentColor : .labelColor))
    }

    /// The image, drawn each time with the colours of the appearance it is drawn in.
    static func image(symbolName: String, isOn: Bool) -> NSImage {
        let size = NSSize(width: diameter, height: diameter)
        let image = NSImage(size: size, flipped: false) { bounds in
            (isOn ? NSColor.white : NSColor.systemFill).setFill()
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
