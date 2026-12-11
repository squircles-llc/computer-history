import Foundation

/// Decides for which of the moments the timeline shows the open info is read from the library.
///
/// A moment the user brings the timeline to is read for, whatever it is: the info shows that
/// moment. While a recording plays, the timeline shows another moment at every step it makes,
/// many times a second, and the info says nothing else of most of them: its times are to the
/// second. Then one moment is read for in each second the recording comes to, and the moment
/// at which the recording stops.
nonisolated struct MomentInfoReadings {
    /// The moment the info was last read for; `nil` before the first.
    private(set) var latest: Date?

    /// - Parameter latest: The moment the info shows already, when it shows one.
    init(latest: Date? = nil) {
        self.latest = latest
    }

    /// Whether the info is to be read for a moment the timeline shows, which is then the
    /// latest it was read for.
    /// - Parameter isStepOfPlayback: Whether the timeline came to the moment by itself,
    ///   following the recording as it plays.
    mutating func begin(for date: Date, isStepOfPlayback: Bool) -> Bool {
        if let latest {
            if date == latest { return false }
            let isSameSecond = date.timeIntervalSinceReferenceDate.rounded(.down) == latest.timeIntervalSinceReferenceDate.rounded(.down)
            if isStepOfPlayback, isSameSecond { return false }
        }
        latest = date
        return true
    }
}
