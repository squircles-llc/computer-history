import Foundation
import Testing
@testable import App

/// For which of the moments the timeline shows the open info is read.
@Suite struct MomentInfoReadingsTests {
    private func date(_ seconds: TimeInterval) -> Date { Date(timeIntervalSinceReferenceDate: 800_000_000 + seconds) }

    /// Every moment the user brings the timeline to is read for, however near the one before;
    /// the same moment is not read for again.
    @Test func everyMomentTheUserGoesToIsReadFor() {
        var readings = MomentInfoReadings()
        let read = [10.2, 10.3, 10.3, 4].map { readings.begin(for: date($0), isStepOfPlayback: false) }
        #expect(read == [true, true, false, true])
        #expect(readings.latest == date(4))
    }

    /// Crossing a break can clear the picture and finish loading its replacement
    /// within a single playback second. Each change affects Get Info.
    @Test func aPictureCanChangeAtTheSameMoment() {
        var readings = MomentInfoReadings()
        let read = [
            readings.begin(for: date(10.1), frameID: 1, isStepOfPlayback: true),
            readings.begin(for: date(10.2), frameID: 2, isStepOfPlayback: true),
            readings.begin(for: date(10.3), frameID: nil, isStepOfPlayback: true),
            readings.begin(for: date(10.3), frameID: nil, isStepOfPlayback: false),
            readings.begin(for: date(10.3), frameID: 3, isStepOfPlayback: true),
            readings.begin(for: date(10.3), frameID: 3, isStepOfPlayback: false),
            readings.begin(for: date(10.3), frameID: 4, isStepOfPlayback: false),
            readings.begin(for: date(10.4), frameID: 5, isStepOfPlayback: true),
            readings.begin(for: date(10.4), frameID: 5, isStepOfPlayback: false)
        ]
        #expect(read == [true, false, true, false, true, false, true, false, true])
    }

    /// While a recording plays, one moment is read for in each second it comes to, and then
    /// the moment it stops at.
    @Test func aRecordingThatPlaysIsReadForOnceASecond() {
        // The info was opened on a moment, which it shows.
        var readings = MomentInfoReadings(latest: date(10.2))
        // Thirty steps a second for three seconds.
        let steps = (1...90).map { date(10.2 + Double($0) / 30) }
        let read = steps.filter { readings.begin(for: $0, isStepOfPlayback: true) }
        #expect(read.map { $0.timeIntervalSince(date(0)).rounded(.down) } == [11, 12, 13])
        // The recording stops between two seconds: the info is of the moment it rests at.
        let rest = steps[89]
        #expect(readings.latest != rest)
        let atRest = [rest, rest].map { readings.begin(for: $0, isStepOfPlayback: false) }
        #expect(atRest == [true, false])
    }
}
