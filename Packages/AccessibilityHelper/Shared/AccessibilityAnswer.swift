import Foundation

/// What the accessibility process answers to a question.
nonisolated enum AccessibilityAnswer: Codable, Sendable, Equatable {
    case permitted
    /// The element that was asked about belongs to a process that the question excluded,
    /// or to the app that the accessibility process works for. Nothing was read of it.
    case excluded
    case element(AccessibilityElement)
    /// What is at the place is not known: nothing was found there, or the request for it
    /// failed. That is not an answer that the place belongs to any app.
    case elementUnknown
    /// `nil` when no element has the keyboard.
    case focus(AccessibilityFocus?)
    /// Which element has the keyboard, or whether it is a password field, is not known: a
    /// request about it failed. That is not an answer that no password field has it.
    case focusUnknown
    case focusedWindow(AccessibilityWindow?)
    /// - Parameter tree: What the process did with the request to build its tree, when it was asked.
    case windowContent(WindowContent?, tree: TreeRequest?)
    case windowDocument(url: String?, document: String?)
    /// `nil` when the tree could not be read in full.
    case notifications([NotificationBanner]?)
    /// Whether a button of that name was found and took the press.
    case pressed(Bool)
}
