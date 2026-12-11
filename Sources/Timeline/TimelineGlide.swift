import QuartzCore

/// The drawing of the timeline catching up with a scroll position that has jumped: how far
/// behind the scroll position the drawing is in each frame, from all of the distance at
/// first to none at the end, fast at first and settling at the end, like something arriving.
///
/// The glide's time starts at its first frame, whenever that comes: the work a jump sets
/// off can hold the first frame back, and no part of the way is skipped for it. Each frame
/// is placed for the time it will be shown.
nonisolated struct TimelineGlide {
    static let duration: CFTimeInterval = 0.3

    /// How far the drawing was behind the scroll position when the glide began, in points.
    let distance: CGFloat
    /// The time of the frame before the glide's first, once the first has come.
    private(set) var start: CFTimeInterval?

    init(distance: CGFloat) {
        self.distance = distance
    }

    /// How far behind the drawing is in a frame.
    /// - Parameters:
    ///   - frameAt: The time of the frame before it, as a display link gives it (`timestamp`).
    ///   - shownAt: When the frame will be shown (`targetTimestamp`).
    mutating func shift(frameAt: CFTimeInterval, shownAt: CFTimeInterval) -> CGFloat {
        let start = start ?? frameAt
        self.start = start
        return Self.shift(of: distance, after: shownAt - start)
    }

    /// Whether the frame shown at `shownAt` is the glide's last.
    func isOver(shownAt: CFTimeInterval) -> Bool {
        start.map { shownAt - $0 >= Self.duration } ?? false
    }

    /// How far the drawing still is from the scroll position, a time after a glide over
    /// `distance` began.
    static func shift(of distance: CGFloat, after elapsed: TimeInterval) -> CGFloat {
        let progress = min(max(elapsed / duration, 0), 1)
        return progress < 1 ? distance * CGFloat(pow(1 - progress, 3)) : 0
    }
}
