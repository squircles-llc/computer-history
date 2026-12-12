import AppKit
import Darwin

/// Who sent an Apple event to the app, read from the event itself as it arrives (its
/// `keySenderPIDAttr`), so that what a reopen or a quit does is decided before anything is
/// drawn or asked.
///
/// An event is sent as the program that asks: the event's sender is that program's process,
/// also when Launch Services sends it on the program's behalf (measured: a reopen by `open`
/// named the `open` process, and a quit by `osascript` or by `NSRunningApplication.terminate()`
/// named that program). A click on a notification's body has the notification daemon,
/// `usernoted`, bring the app to the front through Launch Services ("Bringing app … front for
/// response" is its own message), so the reopen that comes with the click names `usernoted`.
/// The Dock sends its Quit itself, with `AESendMessage`, so the quit names the Dock.
nonisolated enum AppleEventSender: Equatable, Sendable {
    /// The system's notification daemon: the reopen that comes with a click on a notification.
    case notifications
    /// The Dock: the user chose Quit in the app's Dock menu, or clicked its Dock icon.
    case dock
    /// Another program: the Finder, `open`, a script, the system logging out.
    case other
    /// The event does not say, or its sender is gone.
    case unknown

    /// The notification daemon's executable.
    static let notificationDaemon = "/usr/sbin/usernoted"
    /// The Dock's executable.
    static let dockExecutable = "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock"

    init(_ event: NSAppleEventDescriptor?) {
        self.init(pid: event?.attributeDescriptor(forKeyword: AEKeyword(keySenderPIDAttr))?.int32Value ?? 0)
    }

    /// The sender of the process `pid`; `.unknown` for none.
    init(pid: pid_t) {
        self.init(executable: pid > 0 ? Self.executable(of: pid) : nil)
    }

    init(executable: String?) {
        guard let executable else {
            self = .unknown
            return
        }
        self = switch executable {
        case Self.notificationDaemon: .notifications
        case Self.dockExecutable: .dock
        default: .other
        }
    }

    /// The path of a running process's executable; `nil` once it has ended.
    private static func executable(of pid: pid_t) -> String? {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = Int(proc_pidpath(pid, &path, UInt32(path.count)))
        guard length > 0 else { return nil }
        return String(decoding: path[..<length].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
