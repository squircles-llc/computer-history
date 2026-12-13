import Foundation

/// Decides for which of the moments the timeline shows the open info is read from the library.
///
/// A moment the user brings the timeline to is read for, whatever it is: the info shows that
/// moment. While a recording plays, the timeline shows another moment at every step it makes,
/// many times a second, and the info says nothing else of most of them: its times are to the
/// second. Then one moment is read for in each second the recording comes to, and the moment
/// at which the recording stops. When a frame becomes eligible to supply details or stops being
/// eligible, read again even if the moment falls in the same second.
nonisolated struct MomentInfoReadings {
    /// The moment the info was last read for; `nil` before the first.
    private(set) var latest: Date?
    private var latestFrameID: Int64?

    /// - Parameter latest: The moment the info shows already, when it shows one.
    init(latest: Date? = nil) {
        self.latest = latest
    }

    /// Whether the info is to be read for a moment the timeline shows, which is then the
    /// latest it was read for.
    /// - Parameter frameID: The frame eligible to supply details, if any.
    /// - Parameter isStepOfPlayback: Whether the timeline came to the moment by itself,
    ///   following the recording as it plays.
    mutating func begin(for date: Date, frameID: Int64? = nil, isStepOfPlayback: Bool) -> Bool {
        if let latest {
            if date == latest, frameID == latestFrameID { return false }
            if date != latest, isStepOfPlayback, (frameID == nil) == (latestFrameID == nil),
               date.timeIntervalSinceReferenceDate.rounded(.down) == latest.timeIntervalSinceReferenceDate.rounded(.down) {
                return false
            }
        }
        latestFrameID = frameID
        latest = date
        return true
    }
}
