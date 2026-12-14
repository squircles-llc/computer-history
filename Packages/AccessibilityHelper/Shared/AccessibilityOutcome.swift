import Foundation

/// What became of a question in the accessibility process. Only `answer` says something of
/// another app; the others say why nothing is known, and none of them is an answer.
nonisolated enum AccessibilityOutcome: Codable, Sendable, Equatable {
    case answer(AccessibilityAnswer)
    /// The system does not let the process use the Accessibility API. It asked nothing.
    case refused
    /// The process already works on as many questions of this kind as it takes at a time.
    case busy
    /// The answer is longer than a message may be.
    case tooLong
}
