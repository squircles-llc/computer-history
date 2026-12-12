#if DEBUG
import AppKit
import OSLog
import Synchronization

/// Why a Debug build runs. A Debug build is for tests and for looking at the interface, never
/// for recording: whatever launched it, its recorders read nothing (`SystemSources.recordingNothing()`).
/// It runs only for a purpose that ends: hosting unit tests, which the test runner ends; under a
/// debugger, which ends it; or for a process named by `-launchOwner <pid>` (the stage's script,
/// a UI test), with which it ends. Any other launch, such as one by Launch Services that lost
/// the test runner's environment, ends at once, so that no Debug copy is left running unseen.
nonisolated enum DebugLaunch: Equatable {
    case hostingTests
    case debugged
    case owned(by: pid_t)
    case unowned

    /// The launch argument that names the process the app belongs to.
    static let ownerArgument = "launchOwner"

    /// The purpose of a launch, from what the process was given. An owner named comes before a
    /// debugger, so that the app still ends with it while it is debugged.
    /// - Parameters:
    ///   - environment: The process's environment.
    ///   - arguments: The process's arguments.
    ///   - isTraced: Whether a debugger is attached.
    ///   - isRunning: Whether a process of that identifier runs, other than this one.
    static func purpose(environment: [String: String], arguments: [String], isTraced: Bool, isRunning: (pid_t) -> Bool) -> DebugLaunch {
        if environment["XCTestConfigurationFilePath"] != nil { return .hostingTests }
        // Only the argument itself: a value kept in the app's settings under the same name is
        // not a launch's owner.
        if let index = arguments.firstIndex(of: "-" + ownerArgument), index + 1 < arguments.endIndex,
           let owner = pid_t(arguments[index + 1]), owner > 0, isRunning(owner) {
            return .owned(by: owner)
        }
        if isTraced { return .debugged }
        return .unowned
    }

    /// The purpose of this process's launch.
    static var current: DebugLaunch {
        let me = getpid()
        return purpose(
            environment: ProcessInfo.processInfo.environment,
            arguments: CommandLine.arguments,
            isTraced: isTraced,
            isRunning: { $0 != me && kill($0, 0) == 0 }
        )
    }

    /// Whether the process that owned the launch has ended: the app then quits without asking.
    static let ownerHasEnded = Mutex(false)

    private static var isTraced: Bool {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var name: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&name, 4, &info, &size, nil, 0) == 0 else { return false }
        return info.kp_proc.p_flag & P_TRACED != 0
    }

    /// Ends the process now when the launch has no purpose.
    static func exitIfUnowned(_ launch: DebugLaunch) {
        guard launch == .unowned else { return }
        Logger(subsystem: "App", category: "Launch").fault(
            "A Debug build runs only to host tests, under a debugger, or with -\(ownerArgument, privacy: .public) <pid> of a running process; this launch had none."
        )
        exit(EXIT_FAILURE)
    }
}

/// Quits the app when the process that owns its launch ends, however it ends, also while an
/// alert or a menu runs: the end is watched off the main thread, whose queue waits while a menu
/// or an alert runs, and the quit is put on the main run loop in every mode; an alert's
/// session is ended first, since AppKit does not quit from inside one.
final class LaunchOwnerWatch: Sendable {
    private let source: any DispatchSourceProcess

    init(owner: pid_t) {
        source = DispatchSource.makeProcessSource(identifier: owner, eventMask: .exit, queue: .global(qos: .userInitiated))
        source.setEventHandler {
            DebugLaunch.ownerHasEnded.withLock { $0 = true }
            Self.quit()
        }
        source.resume()
        // The owner may have ended before the source was made.
        if kill(owner, 0) != 0 { exit(EXIT_SUCCESS) }
    }

    /// Quits on the next turns of the main run loop, in every mode, so that a menu's or an
    /// alert's loop runs it too.
    static func quit() {
        later {
            if NSApp.modalWindow != nil { NSApp.abortModal() }
            later { NSApp.terminate(nil) }
        }
    }

    private static func later(_ work: @escaping @MainActor () -> Void) {
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) { MainActor.assumeIsolated(work) }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }
}
#endif
