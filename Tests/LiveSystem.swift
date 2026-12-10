import Foundation
import Testing

extension Trait where Self == ConditionTrait {
    /// For a test that reads the Mac it runs on: its windows, its devices, other apps, or
    /// a web page through the system's own web processes. Such a test runs only when asked
    /// for (pass `TEST_RUNNER_LIVE_SYSTEM=1` to `xcodebuild`), so that a run of the unit
    /// tests asks the system for nothing that needs a permission.
    static var liveSystem: Self {
        .enabled(if: ProcessInfo.processInfo.environment["LIVE_SYSTEM"] != nil)
    }
}
