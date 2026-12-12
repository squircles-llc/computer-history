import Foundation

nonisolated struct CaptureConfiguration: Sendable {
    /// Time between two images of the same display.
    var interval: TimeInterval = 2
    /// Apps whose windows are left out of every frame.
    var excludedApps: ExcludedApps = .none
    /// A request can wait on another queue after leaving the recorder.
    var isCurrent: @Sendable () -> Bool = { true }
}
