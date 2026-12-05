import CoreGraphics

/// Decides whether a display has changed enough since the last kept frame to keep another.
///
/// A blinking insertion point or the menu bar clock redraws a few pixels every second;
/// keeping a frame for each would fill the library with identical images. The changed area comes from the rectangles ScreenCaptureKit
/// reports with every frame, so no pixels are compared here.
nonisolated struct ChangeFilter: Sendable {
    /// A frame is kept once at least this many pixels changed outside the menu bar.
    static let minimumChangedPixelCount: CGFloat = 1000

    /// Rows at the top of the frame, in pixels, whose changes do not count.
    private let menuBarHeight: CGFloat
    /// Changes seen since the last kept frame. Slow changes add up across skipped frames
    /// (typing a line one letter at a time), while a region that redraws repeatedly
    /// (a blinking insertion point) counts once.
    private var pendingRects: [CGRect] = []
    private var hasKeptFrame = false

    init(menuBarHeight: CGFloat) {
        self.menuBarHeight = menuBarHeight
    }

    /// - Parameter changedRects: The regions redrawn since the previous frame, in pixels
    ///   from the top-left corner, or `nil` when the system did not report them.
    mutating func shouldKeepFrame(changedRects: [CGRect]?) -> Bool {
        guard hasKeptFrame, let changedRects else {
            keep()
            return true
        }
        let countedArea = CGRect(x: 0, y: menuBarHeight, width: .greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        for rect in changedRects {
            let counted = rect.intersection(countedArea)
            guard !counted.isEmpty, !pendingRects.contains(where: { $0.contains(counted) }) else { continue }
            pendingRects.removeAll { counted.contains($0) }
            pendingRects.append(counted)
        }
        let changedPixelCount = pendingRects.reduce(0) { $0 + $1.width * $1.height }
        guard changedPixelCount >= Self.minimumChangedPixelCount else { return false }
        keep()
        return true
    }

    private mutating func keep() {
        hasKeptFrame = true
        pendingRects.removeAll(keepingCapacity: true)
    }
}
