import Foundation

/// What is at a point of the screen, as the app there tells.
nonisolated struct AccessibilityElement: Codable, Sendable, Equatable {
    /// The process the element belongs to; `nil` when the system does not tell.
    var process: pid_t?
    /// The app of that process, as the system's list of running apps names it: read by
    /// the accessibility process when it read the element. `nil` when the process is no
    /// running app.
    var bundleID: String?
    var applicationName: String?
    var role: String?
    var subrole: String?
    /// The element's title, or its description when it has no title.
    var title: String?
    var identifier: String?
    /// The title of the window the element is in.
    var window: String?
}
