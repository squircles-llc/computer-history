import AppKit

/// The symbols of markers, from the app's asset catalog (`Scripts/MakeSymbols.swift` makes
/// them): the ticks of a scale with the middle one taller, as a marked tick stands out on the
/// timeline. In `marker` the middle tick is the primary layer and the others the secondary
/// one; `marker.reversed` has the same outlines at the other levels.
enum MarkerSymbol {
    /// The colour of a marker, of its tick on the timeline and of the tall tick of its symbol:
    /// the accent colour.
    static var color: NSColor { .controlAccentColor }

    /// A marker, and the markers as a whole, to be configured and tinted where it is shown.
    static var marker: NSImage { named("marker") }

    /// Adding a marker: the marker in hierarchical rendering, the middle tick primary, in the
    /// tint of where it is shown, so that a menu draws it as it draws its text, highlighted
    /// or not.
    static var add: NSImage { hierarchical("marker") }

    /// Deleting a marker: the marker in hierarchical rendering with the middle tick secondary
    /// and the others primary.
    static var delete: NSImage { hierarchical("marker.reversed") }

    /// The symbol of a moment that has a marker: its tall tick in the marker's colour and the
    /// other ticks in `others`, at the size of `font`.
    static func marked(font: NSFont, others: NSColor) -> NSImage {
        let configuration = NSImage.SymbolConfiguration(pointSize: font.pointSize, weight: .regular)
            .applying(.init(paletteColors: [color, others]))
        return marker.withSymbolConfiguration(configuration) ?? NSImage()
    }

    private static func named(_ name: String) -> NSImage {
        // A copy, as the catalog gives one shared image by its name.
        (NSImage(named: name)?.copy() as? NSImage) ?? NSImage()
    }

    private static func hierarchical(_ name: String) -> NSImage {
        named(name).withSymbolConfiguration(.preferringHierarchical()) ?? NSImage()
    }
}
