#if DEBUG
import Foundation
import Testing
@testable import App

/// A Debug build runs only for a purpose that ends; any other launch ends at once.
@Suite struct DebugLaunchTests {
    private let running: (pid_t) -> Bool = { $0 == 42 }

    private func purpose(_ environment: [String: String] = [:], arguments: [String] = [], traced: Bool = false) -> DebugLaunch {
        DebugLaunch.purpose(environment: environment, arguments: ["App"] + arguments, isTraced: traced, isRunning: running)
    }

    @Test func aLaunchRunsOnlyForAPurposeThatEnds() {
        #expect(purpose(["XCTestConfigurationFilePath": ""]) == .hostingTests)
        #expect(purpose(traced: true) == .debugged)
        #expect(purpose(arguments: ["-launchOwner", "42"]) == .owned(by: 42))
        // An owner named is kept while a debugger is attached, so the app still ends with it.
        #expect(purpose(arguments: ["-launchOwner", "42"], traced: true) == .owned(by: 42))
        // Launch Services' launch of a test host that lost the runner's environment.
        #expect(purpose(["XCTestSessionIdentifier": "x"]) == .unowned)
        // An owner that has ended, a value no process can have, or no value.
        #expect(purpose(arguments: ["-launchOwner", "7"]) == .unowned)
        #expect(purpose(arguments: ["-launchOwner", "-1"]) == .unowned)
        #expect(purpose(arguments: ["-launchOwner", "4294967296"]) == .unowned)
        #expect(purpose(arguments: ["-launchOwner"]) == .unowned)
    }

    @Test func theTestHostIsKnownAsOne() {
        #expect(DebugLaunch.current == .hostingTests)
    }
}
#endif
