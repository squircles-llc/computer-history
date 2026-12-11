import AppKit

/// The symbols of markers, from the app's asset catalog (`Scripts/MakeSymbols.swift` makes
/// them): the ticks of a scale with the middle one taller, as a marked tick stands out on the
/// timeline, alone or with a plus or a minus. The middle tick is the primary layer and the
/// others the secondary one.
enum MarkerSymbol: String {
    /// A marker, and the markers as a whole.
    case marker = "marker"
    /// Adding a marker.
    case add = "marker.badge.plus"
    /// Deleting a marker.
    case delete = "marker.badge.minus"

    /// The colour of a marker: of its tick on the timeline and of the tall tick of its symbol.
    static let color = NSColor.systemYellow

    /// The symbol, to be configured and tinted where it is shown.
    var image: NSImage {
        // A copy, as the catalog gives one shared image by its name.
        (NSImage(named: rawValue)?.copy() as? NSImage) ?? NSImage()
    }

    /// The symbol of a moment that has a marker: its tall tick in the marker's colour and the
    /// other ticks in `others`, at the size of `font`.
    static func marked(font: NSFont, others: NSColor) -> NSImage {
        let configuration = NSImage.SymbolConfiguration(pointSize: font.pointSize, weight: .regular)
            .applying(.init(paletteColors: [color, others]))
        return marker.image.withSymbolConfiguration(configuration) ?? NSImage()
    }
}
