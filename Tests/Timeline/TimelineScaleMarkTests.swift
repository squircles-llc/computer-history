import Foundation
import Testing
@testable import App

@Suite struct TimelineScaleMarkTests {
    private let utc = TimeZone(identifier: "UTC")!

    /// A moment is stood for by the nearest tick that is at least half faded in, and
    /// that is always one of the ticks the scale draws.
    @Test func aMomentIsStoodForByTheNearestClearTick() throws {
        // At 2 points per second the 2 s ticks are 4 points apart and only beginning to
        // show; the 10 s ticks, 20 points apart, are the finest clear ones.
        let scale = TimelineScale(pointsPerSecond: 2, timeZone: utc)
        #expect(scale.markStep == 10)
        let mark = try #require(scale.mark(for: Date(timeIntervalSince1970: 1_000_007)))
        #expect(mark == Date(timeIntervalSince1970: 1_000_010))
        let ticks = scale.ticks(from: Date(timeIntervalSince1970: 999_990), to: Date(timeIntervalSince1970: 1_000_020))
        #expect(ticks.contains { $0.date == mark && $0.opacity >= 0.5 })
    }

    /// Moments closer together than a step share a tick; zooming in separates them.
    @Test func nearbyMomentsShareATickUntilZoomedIn() {
        let first = Date(timeIntervalSince1970: 1_000_001), second = Date(timeIntervalSince1970: 1_000_002)
        let coarse = TimelineScale(pointsPerSecond: 2, timeZone: utc)
        #expect(coarse.mark(for: first) == coarse.mark(for: second))
        let fine = TimelineScale(pointsPerSecond: 8, timeZone: utc)
        #expect(fine.mark(for: first) != fine.mark(for: second))
    }
}
