import Foundation
import Testing
@testable import App

/// At which steps of a recording as it plays the overlay shows another moment: all the
/// others change only the timeline's position.
struct PlaybackMomentsTests {
    private static func date(_ seconds: TimeInterval) -> Date { Date(timeIntervalSinceReferenceDate: 800_000_000 + seconds) }

    @Test func aMomentIsShownOnceInEachSecond() {
        var moments = PlaybackMoments()
        let isFirstDue = moments.isDue(at: Self.date(0.4))
        #expect(isFirstDue)
        // A display that refreshes 120 times a second: the rest of this second, and two more.
        var shown: [TimeInterval] = []
        for step in 1...312 {
            let seconds = 0.4 + Double(step) / 120
            if moments.isDue(at: Self.date(seconds)) { shown.append(seconds) }
        }
        #expect(shown.count == 3)
        #expect(shown.map { $0.rounded(.down) } == [1, 2, 3])
        // Each is the first step in its second.
        #expect(shown.allSatisfy { $0 - $0.rounded(.down) < 1.0 / 120 })
    }

    @Test func aMomentIsShownWhenTheNextFrameWasRecorded() {
        var moments = PlaybackMoments()
        func isDue(_ seconds: TimeInterval) -> Bool { moments.isDue(at: Self.date(seconds)) }
        #expect(isDue(10.1))
        moments.nextFrame = Self.date(10.5)
        #expect(!isDue(10.2))
        #expect(!isDue(10.499))
        #expect(isDue(10.5))
        // The frame after that one is not known yet: nothing more in this second.
        #expect(moments.nextFrame == nil)
        #expect(!isDue(10.6))
        #expect(!isDue(10.99))
        #expect(isDue(11))
        // A frame said to come next that the recording has passed is shown at the next step.
        moments.nextFrame = Self.date(10.9)
        #expect(isDue(11.01))
        #expect(!isDue(11.02))
    }
}
