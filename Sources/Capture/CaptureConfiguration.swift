import Foundation

nonisolated struct CaptureConfiguration: Sendable, Equatable {
    /// Time between two images of the same display.
    var interval: TimeInterval = 2
    /// Apps whose windows are left out of every frame.
    var excludedBundleIDs: Set<String> = []
}
