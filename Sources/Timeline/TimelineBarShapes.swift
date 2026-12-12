import SwiftUI

/// The glass bars drawn with public API: for each tint, one shape of clear glass made of a
/// rounded bar for each session. `TimelineBarGlass` draws the bars this way only when the
/// system's glass layers are not as it expects.
///
/// It is the cheapest public way, and still costs the main thread 20 ms or more for several
/// hundred bars at each change: SwiftUI joins a shape's parts into one outline and draws its
/// distance field as a picture. That takes longer the more different curves the parts have.
@MainActor @Observable
final class TimelineBarShapes {
    struct Shape: Identifiable, Equatable {
        var id: Int
        var tint: NSColor
        /// The bars, in the coordinates of a view with its origin at the top left.
        var bars: [CGRect]
    }

    var shapes: [Shape] = []

    /// The corner radius of a bar, whichever way it is drawn: half its height, or half its
    /// width when it is narrower, rounded down to the device pixel, so that bars of nearly
    /// the same width have the same ends. A shape's outline is worked out the faster the
    /// fewer different curves its parts have.
    nonisolated static func cornerRadius(of bar: CGRect, pixelsPerPoint: CGFloat) -> CGFloat {
        (min(bar.width, bar.height) / 2 * pixelsPerPoint).rounded(.down) / pixelsPerPoint
    }
}

struct TimelineBarShapesView: View {
    let model: TimelineBarShapes
    @Environment(\.displayScale) private var pixelsPerPoint

    var body: some View {
        // The shapes are rendered together, and with no spacing none flows into another.
        GlassEffectContainer(spacing: 0) {
            ZStack {
                ForEach(model.shapes) { shape in
                    // Clear glass carries a tint at full strength, where regular glass grays it.
                    Color.clear.glassEffect(.clear.tint(Color(nsColor: shape.tint)), in: Bars(rects: shape.bars, pixelsPerPoint: pixelsPerPoint))
                }
            }
        }
        // The bars are placed in the track's coordinates, which run left to right in every
        // language.
        .environment(\.layoutDirection, .leftToRight)
    }

    private nonisolated struct Bars: SwiftUI.Shape {
        var rects: [CGRect]
        var pixelsPerPoint: CGFloat

        func path(in _: CGRect) -> Path {
            var path = Path()
            for rect in rects {
                let radius = TimelineBarShapes.cornerRadius(of: rect, pixelsPerPoint: pixelsPerPoint)
                path.addRoundedRect(in: rect, cornerSize: CGSize(width: radius, height: radius))
            }
            return path
        }
    }
}
