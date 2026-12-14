import CoreGraphics
import Foundation

/// The notifications that Notification Center shows, as its accessibility tree gives them:
/// each banner and alert with the identifier of its record and its frame. The app asks its
/// accessibility process for them (`reading(through:)`); a test gives its own.
nonisolated struct NotificationBanners: Sendable {
    /// Reads the notifications that the process `processID` shows; `nil` when its tree
    /// cannot be read in full.
    var read: @Sendable (_ processID: pid_t) -> [NotificationBanner]?

    /// The notifications as the accessibility process reads them.
    static func reading(through reader: AccessibilityReader) -> NotificationBanners {
        NotificationBanners { reader.notifications(of: $0) }
    }
}
