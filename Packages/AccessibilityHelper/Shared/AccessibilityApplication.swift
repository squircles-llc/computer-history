import Foundation

/// The app of the process an element belongs to, as the accessibility process read it
/// from the system's list of running apps when it read the element. Each case is said:
/// an answer never leaves it out, so what is not known is not taken for no app.
nonisolated enum AccessibilityApplication: Codable, Sendable, Equatable {
    /// A running app, with the bundle identifier and the name the list has for it.
    case app(bundleID: String?, name: String?)
    /// The process is no running app, or the system does not tell the element's process.
    case noApp
    /// The list could not be asked. The element may be of any app.
    case unknown

    var bundleID: String? {
        if case .app(let bundleID, _) = self { bundleID } else { nil }
    }

    var name: String? {
        if case .app(_, let name) = self { name } else { nil }
    }
}
