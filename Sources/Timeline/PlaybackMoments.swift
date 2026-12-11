import Foundation

/// Decides at which steps of a recording as it plays the overlay shows another moment.
///
/// The timeline is placed where the sound is at every refresh of the display. What else the
/// overlay shows of the moment changes far less often: the time and the info are to the
/// second, and the picture is another only when another frame was recorded. So a step
/// shows its moment when it is the first in its second, or the first at or after the next
/// frame; at every other step only the timeline's position changes.
nonisolated struct PlaybackMoments {
    /// The second of the moment shown last; `nil` before the first.
    private var second: TimeInterval?
    /// When the frame after the one shown was recorded, once that is known: the picture is
    /// another from then on. Forgotten when a moment is shown, since it is asked again for
    /// that moment.
    var nextFrame: Date?

    /// Whether a step that comes to `date` shows its moment, which is then the one shown last.
    mutating func isDue(at date: Date) -> Bool {
        let second = date.timeIntervalSinceReferenceDate.rounded(.down)
        guard second != self.second || nextFrame.map({ date >= $0 }) == true else { return false }
        self.second = second
        nextFrame = nil
        return true
    }
}
