import AppKit

/// A symbol in a filled circle, the image of a menu row that is turned on and off by choosing
/// it, as the system's menu bar menus show their networks and sound outputs: while on, the
/// circle has the accent colour and the symbol the colour of content on it; while off, the
/// circle has the system's fill for small shapes and the symbol has the label colour.
enum CircleSymbol {
    /// 26 points: the image AppKit holds in an item with a subtitle without making the item
    /// taller.
    static let diameter: CGFloat = 26
    /// The symbol at the menu's text size.
    static let symbolPointSize: CGFloat = 13

    /// The image, drawn each time with the colours of the appearance it is drawn in.
    static func image(symbolName: String, isOn: Bool) -> NSImage {
        let size = NSSize(width: diameter, height: diameter)
        let image = NSImage(size: size, flipped: false) { bounds in
            (isOn ? NSColor.controlAccentColor : NSColor.systemFill).setFill()
            NSBezierPath(ovalIn: bounds).fill()
            let configuration = NSImage.SymbolConfiguration(pointSize: symbolPointSize, weight: .regular)
                .applying(.init(paletteColors: [isOn ? AccentContent.color(in: .currentDrawing()) : .labelColor]))
            guard let symbol = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?.withSymbolConfiguration(configuration) else {
                return true
            }
            let origin = NSPoint(x: (bounds.width - symbol.size.width) / 2, y: (bounds.height - symbol.size.height) / 2)
            symbol.draw(in: NSRect(origin: origin, size: symbol.size))
            return true
        }
        image.isTemplate = false
        return image
    }
}
