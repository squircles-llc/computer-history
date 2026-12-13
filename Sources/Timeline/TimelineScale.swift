import Foundation

/// The ticks of the timeline's scale.
///
/// Ticks stand at fixed moments of clock time: every second, every 2 seconds, every
/// 10 seconds, every minute, every hour and so on. Zooming never moves a tick to another moment; it only
/// decides how fine the finest ticks shown are, and how prominent each level is.
nonisolated struct TimelineScale {
    struct Tick: Equatable {
        let date: Date
        /// How prominent the tick is, from 0 (just appearing) to 1 (fully grown).
        let prominence: Double
        /// How opaque the tick is, from 0 to 1. Fine ticks fade in as zooming makes room for them.
        let opacity: Double
    }

    /// Tick intervals in seconds. Each divides the next, so a coarser tick always falls on
    /// a finer one and a moment keeps its tick at every zoom.
    ///
    /// The steps between them are kept small, because the finest ticks shown are as far
    /// apart as the step to the next finer interval allows, and the tick that stands for a
    /// moment can be half that distance from it. Sixty has a factor of five, so seconds
    /// and minutes each need one step of five: 2 to 10. For minutes it lies at a scale
    /// smaller than the timeline zooms out to.
    static let intervals: [TimeInterval] = [1, 2, 10, 30, 60, 120, 600, 1800, 3600, 7200, 21600, 43200, 86400]

    /// Ticks closer together than this are not drawn; they fade in up to `fullSpacing`.
    private static let minimumSpacing: Double = 4
    private static let fullSpacing: Double = 8
    /// A level whose ticks are this far apart has reached full prominence.
    private static let prominentSpacing: Double = 240

    var pointsPerSecond: Double
    /// Hour and day ticks follow this zone's clock.
    var timeZone: TimeZone = .current

    /// The spacing of the ticks that can stand for a moment: the finest ones that are at
    /// least half faded in. A fainter tick is too slight to be the playhead tick or to carry a color.
    var momentTickStep: TimeInterval? {
        Self.intervals.first { $0 * pointsPerSecond >= (Self.minimumSpacing + Self.fullSpacing) / 2 }
    }

    /// The tick that stands for `date`, the moment tick: the nearest of those. It is the
    /// playhead tick of the moment shown, and the tick a marker at `date` colours.
    /// The later tick wins a tie. At either end only a tick on the ruler can win.
    func momentTick(for date: Date, on layout: TimelineLayout? = nil) -> Date? {
        guard let step = momentTickStep else { return nil }
        let zoneOffset = TimeInterval(timeZone.secondsFromGMT(for: date))
        let earlier = Date(timeIntervalSince1970: ((date.timeIntervalSince1970 + zoneOffset) / step).rounded(.down) * step - zoneOffset)
        let later = earlier + step
        if let layout {
            if earlier < layout.start { return later <= layout.end ? later : nil }
            if later > layout.end { return earlier }
        }
        return date < earlier + step / 2 ? earlier : later
    }

    private var finestLevel: Int? { Self.intervals.firstIndex { $0 * pointsPerSecond >= Self.minimumSpacing } }

    /// The last tick the scale can show without showing part of a future tick.
    func lastTick(through date: Date) -> Date? {
        guard let finest = finestLevel else { return nil }
        let step = Self.intervals[finest]
        let zoneOffset = TimeInterval(timeZone.secondsFromGMT(for: date))
        return Date(timeIntervalSince1970: ((date.timeIntervalSince1970 + zoneOffset) / step).rounded(.down) * step - zoneOffset)
    }

    /// The ticks between two dates, in order.
    func ticks(from start: Date, to end: Date) -> [Tick] {
        guard let finest = finestLevel, start <= end
        else { return [] }
        // Counting in local clock time puts hour and day ticks on the hour and at midnight.
        let zoneOffset = TimeInterval(timeZone.secondsFromGMT(for: start))
        let step = Self.intervals[finest]
        let first = ((start.timeIntervalSince1970 + zoneOffset) / step).rounded(.up)
        let last = ((end.timeIntervalSince1970 + zoneOffset) / step).rounded(.down)
        guard first <= last else { return [] }
        return stride(from: first, through: last, by: 1).map { index in
            let clockTime = index * step
            // A tick belongs to the coarsest interval that lands on it.
            let level = Self.intervals.lastIndex { clockTime.truncatingRemainder(dividingBy: $0) == 0 } ?? finest
            let spacing = Self.intervals[level] * pointsPerSecond
            let fade = (spacing - Self.minimumSpacing) / (Self.fullSpacing - Self.minimumSpacing)
            let growth = log(spacing / Self.fullSpacing) / log(Self.prominentSpacing / Self.fullSpacing)
            return Tick(
                date: Date(timeIntervalSince1970: clockTime - zoneOffset),
                prominence: min(max(growth, 0), 1), opacity: min(max(fade, 0), 1)
            )
        }
    }
}
