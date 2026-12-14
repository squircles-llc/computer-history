import Foundation

/// What an app did with the request to build the tree of its content.
nonisolated enum TreeRequest: String, Codable, Sendable {
    /// The app builds its tree; what is read now may come before it.
    case taken
    /// The app has no such request, as most apps: its tree is there already.
    case unknown
    /// The app did not answer. It may still be starting.
    case unanswered
}
