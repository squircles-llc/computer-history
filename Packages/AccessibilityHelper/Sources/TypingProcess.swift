import Foundation
import OSLog

/// The process that receives what is typed, as the window server knows it. It is told without
/// asking any app, in less than a tenth of a millisecond, and names the process of a panel
/// that has the keyboard while another app stays the active one, which `NSWorkspace` does not.
/// No public function tells it.
enum TypingProcess {
    static var current: pid_t? {
        guard let functions else { return nil }
        var serialNumber = functions.typing()
        var process: pid_t = 0
        guard serialNumber != 0, functions.process(&serialNumber, &process) == 0, process > 0 else { return nil }
        return process
    }

    /// Both take or give a `ProcessSerialNumber`, which has the size of a `UInt64`.
    private typealias Typing = @convention(c) () -> UInt64
    private typealias Process = @convention(c) (UnsafePointer<UInt64>, UnsafeMutablePointer<pid_t>) -> Int32

    private static let functions: (typing: Typing, process: Process)? = {
        guard let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW),
              let services = dlopen("/System/Library/Frameworks/ApplicationServices.framework/ApplicationServices", RTLD_NOW),
              let typing = dlsym(skyLight, "SLPSGetTypingFocusProcess"), let process = dlsym(services, "GetProcessPID") else {
            Logger(subsystem: "Accessibility", category: "TypingProcess").fault("SLPSGetTypingFocusProcess or GetProcessPID is missing.")
            return nil
        }
        return (unsafeBitCast(typing, to: Typing.self), unsafeBitCast(process, to: Process.self))
    }()
}
