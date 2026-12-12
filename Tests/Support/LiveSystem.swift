import CoreGraphics
import Foundation
import Testing

extension Trait where Self == ConditionTrait {
    /// For a test that reads the Mac it runs on: its windows, its devices, other apps, the
    /// system's models, or a web page through the system's own web processes. Such a test runs only when asked
    /// for (pass `TEST_RUNNER_LIVE_SYSTEM=1` to `xcodebuild`), so that a run of the unit
    /// tests asks the system for nothing that needs a permission.
    static var liveSystem: Self {
        .enabled(if: ProcessInfo.processInfo.environment["LIVE_SYSTEM"] != nil)
    }

    /// For a live-system test that needs someone's session in front: the system's services
    /// that read pictures refuse work while the screen is locked, and nothing is drawn while
    /// the displays sleep. Such a test runs only when asked for and while the screen is open.
    static var liveSystemWithTheScreenOpen: Self {
        .enabled(if: ProcessInfo.processInfo.environment["LIVE_SYSTEM"] != nil && isScreenOpen, "Not asked for, or the screen is locked or asleep")
    }
}

/// Whether the screen is unlocked and its displays are awake.
private var isScreenOpen: Bool {
    let session = CGSessionCopyCurrentDictionary() as? [String: Any]
    let isLocked = session?["CGSSessionScreenIsLocked"] as? Bool ?? false
    return !isLocked && CGDisplayIsAsleep(CGMainDisplayID()) == 0
}
