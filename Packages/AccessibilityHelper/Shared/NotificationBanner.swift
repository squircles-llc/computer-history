import CoreGraphics
import Foundation

/// A notification on the screen.
nonisolated struct NotificationBanner: Codable, Sendable, Equatable {
    /// The identifier of the notification's record; `nil` when the element names none.
    var identifier: UUID?
    /// Where it is drawn, in global display coordinates with the origin at the top left.
    var frame: CGRect
    /// Where the notification can be seen: its frame, and that of the stack it is in,
    /// whose collapsed members are drawn under the one in front.
    var area: CGRect

    /// How long one reading of the notifications on screen may take: an image waits for it.
    static let readingLimit: TimeInterval = 0.25
}
