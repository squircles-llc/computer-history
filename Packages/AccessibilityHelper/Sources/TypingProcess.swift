import Foundation
import OSLog

/// The process that receives what is typed, as the window server knows it. It is told without
/// asking any app, in less than a millisecond, and names the process of a panel
/// that has the keyboard while another app stays the active one, which `NSWorkspace` does not.
/// No public function tells it.
enum TypingProcess {
    /// `nil` when no process receives the keys, as for a moment while the front app changes.
    static var current: pid_t? {
        guard let process = function?(), process > 0 else { return nil }
        return process
    }

    /// It gives the process's identifier itself, not a `ProcessSerialNumber` as its neighbours
    /// do, and always 0 in a process without a connection to the window server. This process
    /// has none of its own accord, so one is made first, which takes about 60 ms, once.
    private static let function: (@convention(c) () -> pid_t)? = {
        guard let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW),
              let connect = dlsym(skyLight, "SLSMainConnectionID"), let typing = dlsym(skyLight, "SLPSGetTypingFocusProcess") else {
            Logger(subsystem: "Accessibility", category: "TypingProcess").fault("SLSMainConnectionID or SLPSGetTypingFocusProcess is missing.")
            return nil
        }
        if unsafeBitCast(connect, to: (@convention(c) () -> Int32).self)() == 0 {
            Logger(subsystem: "Accessibility", category: "TypingProcess").error("The window server gave no connection.")
        }
        return unsafeBitCast(typing, to: (@convention(c) () -> pid_t).self)
    }()
}
