import AppKit

/// The symbols of markers, from the app's asset catalog (`Scripts/MakeSymbols.swift` makes
/// them): the ticks of a scale with the middle one taller, as a marked tick stands out on the
/// timeline. In `marker` the middle tick is the primary layer and the others the secondary
/// one; `marker.reversed` has the same outlines at the other levels.
enum MarkerSymbol {
    /// The colour of a marker, of its tick on the timeline and of the tall tick of its symbol:
    /// the accent colour.
    static var color: NSColor { .controlAccentColor }

    /// A marker, the markers as a whole, and adding one: the marker with its layers
    /// (`LayeredSymbol`), the middle tick primary, in the tint of where it is shown, so that a
    /// menu or a button draws it as it draws its text, highlighted or not.
    static var marker: NSImage { LayeredSymbol.catalog("marker") }

    /// Deleting a marker: the marker with its layers the other way, the middle tick secondary
    /// and the others primary.
    static var delete: NSImage { LayeredSymbol.catalog("marker.reversed") }

    /// The symbol of a moment that has a marker: its tall tick in the marker's colour and the
    /// other ticks in `others`, at the size of `font`.
    static func marked(font: NSFont, others: NSColor) -> NSImage {
        let configuration = NSImage.SymbolConfiguration(pointSize: font.pointSize, weight: .regular)
            .applying(.init(paletteColors: [color, others]))
        return marker.adding(configuration)
    }
}
