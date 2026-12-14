import AppKit
import Testing

/// The app of a process, as the accessibility process reads it without AppKit. The tests
/// read the apps that run on this Mac, so they run only when asked for, as the tests of
/// the app that read the Mac do (pass `TEST_RUNNER_LIVE_SYSTEM=1` to `xcodebuild`).
@Suite(.enabled(if: ProcessInfo.processInfo.environment["LIVE_SYSTEM"] != nil)) struct ProcessApplicationTests {
    /// It is what the system's list of running apps says, for every app that runs now:
    /// the bundle identifier and the name that `NSRunningApplication` gives. The test
    /// compares and keeps nothing.
    @Test func theAppOfAProcessIsWhatTheListOfRunningAppsSays() {
        let running = NSWorkspace.shared.runningApplications
        #expect(!running.isEmpty)
        var different = 0
        for application in running {
            let found = ProcessApplication.of(application.processIdentifier)
            // An app that ended meanwhile is not compared.
            guard !application.isTerminated, NSRunningApplication(processIdentifier: application.processIdentifier) != nil else { continue }
            if found != .app(bundleID: application.bundleIdentifier, name: application.localizedName) { different += 1 }
        }
        #expect(different == 0)
    }

    /// A process that is no running app, and a number that is no process, are no app.
    @Test func aProcessThatIsNoRunningAppIsNoApp() {
        #expect(ProcessApplication.of(1) == .noApp)
        #expect(ProcessApplication.of(99_999_999) == .noApp)
    }
}
