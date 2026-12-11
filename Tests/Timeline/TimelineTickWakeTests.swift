import Foundation
import Testing
@testable import App

@Suite struct TimelineTickWakeTests {
    private func moment(_ seconds: TimeInterval) -> Date { Date(timeIntervalSinceReferenceDate: seconds) }

    /// A tick is raised fully as the playhead crosses it and settles back within the
    /// wake's duration; ticks the playhead has not reached stay as they are.
    @Test func aCrossedTickRisesAndSettles() {
        var wake = TimelineTickWake()
        wake.move(to: moment(0), at: 10)
        #expect(!wake.isActive(at: 10))
        wake.move(to: moment(10), at: 10.04)
        // The tick at 5 s was crossed halfway through the move, at 10.02.
        #expect(wake.strength(of: moment(5), at: 10.02) > 0.99)
        let later = wake.strength(of: moment(5), at: 10.22)
        #expect(later > 0 && later < 0.5)
        #expect(wake.strength(of: moment(5), at: 10.03 + TimelineTickWake.duration) == 0)
        #expect(wake.strength(of: moment(11), at: 10.04) == 0)
        #expect(wake.isActive(at: 10.2) && !wake.isActive(at: 10.05 + TimelineTickWake.duration))
    }

    /// Behind a moving playhead the ticks crossed last stand tallest: a trail.
    @Test func ticksCrossedLaterAreRaisedMore() {
        var wake = TimelineTickWake()
        for step in 0...10 { wake.move(to: moment(Double(step)), at: 10 + Double(step) * 0.016) }
        let strengths = (0...10).map { wake.strength(of: moment(Double($0)), at: 10.16) }
        #expect(strengths == strengths.sorted() && strengths.last == 1 && strengths[0] < strengths[10])
    }

    /// The moments that can be raised are those the playhead passed in the wake's duration.
    @Test func theReachIsThePathWhileTicksSettle() {
        var wake = TimelineTickWake()
        #expect(wake.reach(at: 10) == nil)
        wake.move(to: moment(0), at: 10)
        wake.move(to: moment(10), at: 10.04)
        wake.move(to: moment(4), at: 10.08)
        #expect(wake.reach(at: 10.1) == moment(0)...moment(10))
        #expect(wake.reach(at: 10.09 + TimelineTickWake.duration) == nil)
    }

    /// Moving on after a rest does not count the rest as part of the move, and a reset
    /// (a jump) leaves nothing raised.
    @Test func aRestOrAJumpStartsAfresh() {
        var wake = TimelineTickWake()
        wake.move(to: moment(0), at: 10)
        wake.move(to: moment(10), at: 15)
        // Crossed a moment ago, not somewhere in the five seconds of rest.
        #expect(wake.strength(of: moment(1), at: 15) > 0.9)
        wake.reset()
        wake.move(to: moment(500), at: 15.1)
        #expect(wake.strength(of: moment(300), at: 15.1) == 0 && !wake.isActive(at: 15.1))
    }

    /// A movement is one at any speed: everything crossed between two frames is raised,
    /// however far apart the frames found the playhead.
    @Test func aFastMoveRaisesEverythingItCrossed() {
        var wake = TimelineTickWake()
        for step in 0...5 { wake.move(to: moment(Double(step) * 10_000), at: 10 + Double(step) * 0.016) }
        #expect(wake.strength(of: moment(45_000), at: 10.08) > 0.9)
        #expect(wake.strength(of: moment(5_000), at: 10.08) > 0.5)
        #expect(wake.isActive(at: 10.08))
    }

    /// A frame that comes late does not end the trail: what was raised stays raised.
    @Test func aLateFrameKeepsTheTrail() {
        var wake = TimelineTickWake()
        for step in 0...5 { wake.move(to: moment(Double(step) * 10), at: 10 + Double(step) * 0.016) }
        // Three frames are missed.
        wake.move(to: moment(100), at: 10.08 + 0.064)
        #expect(wake.strength(of: moment(45), at: 10.15) > 0.4)
        #expect(wake.strength(of: moment(75), at: 10.15) > 0.8)
    }
}
