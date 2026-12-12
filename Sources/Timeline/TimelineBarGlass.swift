import SwiftUI

/// The glass bars of the sessions laid out in the timeline: for each app, one shape of
/// clear glass tinted in the app's color, made of a rounded bar for each of its sessions.
///
/// A glass view (`NSGlassEffectView`) is one rounded rectangle with a view graph of its
/// own, which is laid out again whenever the view's frame changes. With a glass view for
/// each of several hundred sessions in view, each step of a zoom took 150 ms on the main
/// thread. One shape for each app makes that work grow with the number of apps, not of
/// sessions: bars that are apart stay apart in one shape, each with its own edges.
///
/// SwiftUI joins a shape's parts into one outline before it makes the glass, and that
/// takes longer the more different curves the parts have. A bar narrower than twice the
/// corner radius has round ends of half its width; each radius is rounded down to the
/// device pixel, so that bars of nearly the same width have the same ends.
@MainActor @Observable
final class TimelineBarGlass {
    struct Shape: Identifiable, Equatable {
        /// The bundle identifier of the app.
        var id: String
        var color: NSColor
        /// The bars, in the coordinates of a view with its origin at the top left.
        var bars: [CGRect]
    }

    var shapes: [Shape] = []
    var cornerRadius: CGFloat = 4
}

struct TimelineBarGlassView: View {
    let glass: TimelineBarGlass
    @Environment(\.displayScale) private var pixelsPerPoint

    var body: some View {
        // The shapes are rendered together, and with no spacing none flows into another.
        GlassEffectContainer(spacing: 0) {
            ZStack {
                ForEach(glass.shapes) { shape in
                    // Clear glass carries a tint at full strength, where regular glass grays it.
                    Color.clear.glassEffect(.clear.tint(Color(nsColor: shape.color)), in: Bars(rects: shape.bars, cornerRadius: glass.cornerRadius, pixelsPerPoint: pixelsPerPoint))
                }
            }
        }
        // The bars are placed in the track's coordinates, which run left to right in every
        // language.
        .environment(\.layoutDirection, .leftToRight)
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
