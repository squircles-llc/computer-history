import Foundation

/// The wake the playhead leaves in the timeline's scale: a tick is raised at the instant
/// the playhead passes a moment (for a tick, the moment at which it stops being the one
/// nearest the playhead) and settles back over a short time, wherever the playhead has
/// moved to since. Scrubbing therefore leaves a trail of raised ticks behind the
/// playhead, longer the faster it goes, and at rest every tick is at its own height.
///
/// The wake remembers only the playhead's recent path; when a tick was crossed is worked
/// out from the path, so ticks need no state of their own.
nonisolated struct TimelineTickWake {
    /// How long a tick takes to settle after the playhead crossed it.
    static let duration: TimeInterval = 0.4

    /// Where the playhead was and when, oldest first.
    private var path: [(time: TimeInterval, moment: Date)] = []

    /// Records that the playhead is at `moment` at `time`.
    mutating func move(to moment: Date, at time: TimeInterval) {
        if let last = path.last {
            guard last.moment != moment else { return }
            // After a rest the playhead set off just now, not when it arrived there. A
            // rest is told from a late frame by its length: once every tick has
            // settled nothing of the old path shows, while a move heard of late, because
            // a frame or two were missed, continues the path it belongs to.
            if time - last.time >= Self.duration { path = [(time, last.moment)] }
        }
        path.append((time, moment))
        // Stretches that ended a whole duration ago have no raised ticks left.
        while path.count > 2, path[1].time <= time - Self.duration { path.removeFirst() }
    }

    /// Forgets the path: after a jump, which crosses nothing the eye could follow.
    mutating func reset() {
        path = []
    }

    /// Whether any tick is still raised at `time`.
    func isActive(at time: TimeInterval) -> Bool {
        guard path.count > 1, let last = path.last else { return false }
        return time - last.time < Self.duration
    }

    /// The moments the playhead passed that can still be raised at `time`: those of the
    /// path's last `duration`. `nil` when it passed none.
    func reach(at time: TimeInterval) -> ClosedRange<Date>? {
        guard isActive(at: time) else { return nil }
        let moments = path.map(\.moment)
        guard let earliest = moments.min(), let latest = moments.max() else { return nil }
        return earliest...latest
    }

    /// How far the tick at `moment` is raised at `time`: 1 as the playhead crosses it,
    /// falling to 0, quickly at first and gently at the end.
    func strength(of moment: Date, at time: TimeInterval) -> Double {
        for index in stride(from: path.count - 1, to: 0, by: -1) {
            let earlier = path[index - 1], later = path[index]
            guard moment >= min(earlier.moment, later.moment), moment <= max(earlier.moment, later.moment) else { continue }
            let fraction = moment.timeIntervalSince(earlier.moment) / later.moment.timeIntervalSince(earlier.moment)
            let crossing = earlier.time + (later.time - earlier.time) * fraction
            let age = max((time - crossing) / Self.duration, 0)
            return age < 1 ? (1 - age) * (1 - age) : 0
        }
        return 0
    }
}
