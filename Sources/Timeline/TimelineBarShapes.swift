import SwiftUI

/// The glass bars drawn with public API: for each tint, one shape of clear glass made of a
/// rounded bar for each session. `TimelineBarGlass` draws the bars this way only when the
/// system's glass layers are not as it expects.
///
/// It is the cheapest public way, and still costs the main thread 20 ms or more for several
/// hundred bars at each change: SwiftUI joins a shape's parts into one outline and draws its
/// distance field as a picture. That takes longer the more different curves the parts have.
/// A bar narrower than twice the corner radius has round ends of half its width; each radius
/// is rounded down to the device pixel, so that bars of nearly the same width have the same
/// ends.
@MainActor @Observable
final class TimelineBarShapes {
    struct Shape: Identifiable, Equatable {
        var id: Int
        var tint: NSColor
        /// The bars, in the coordinates of a view with its origin at the top left.
        var bars: [CGRect]
    }

    var shapes: [Shape] = []
    var cornerRadius: CGFloat = 4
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
                    Color.clear.glassEffect(.clear.tint(Color(nsColor: shape.tint)), in: Bars(rects: shape.bars, cornerRadius: model.cornerRadius, pixelsPerPoint: pixelsPerPoint))
                }
            }
        }
    }

    private nonisolated struct Bars: SwiftUI.Shape {
        var rects: [CGRect]
        var cornerRadius: CGFloat
        var pixelsPerPoint: CGFloat

        func path(in _: CGRect) -> Path {
            var path = Path()
            for rect in rects {
                let radius = (min(cornerRadius, rect.width / 2, rect.height / 2) * pixelsPerPoint).rounded(.down) / pixelsPerPoint
                path.addRoundedRect(in: rect, cornerSize: CGSize(width: radius, height: radius))
            }
            return path
        }
    }
}
