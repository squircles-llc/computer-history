import Foundation

/// What the accessibility process answers to a question.
nonisolated enum AccessibilityAnswer: Codable, Sendable, Equatable {
    case permitted
    /// The element that was asked about belongs to a process that the question excluded.
    /// Nothing was read of it.
    case excluded
    case element(AccessibilityElement?)
    case focus(AccessibilityFocus?)
    case focusedWindow(UInt?)
    /// - Parameter tree: What the process did with the request to build its tree, when it was asked.
    case windowContent(WindowContent?, tree: TreeRequest?)
    case windowDocument(url: String?, document: String?)
    /// `nil` when the tree could not be read in full.
    case notifications([NotificationBanner]?)
}
