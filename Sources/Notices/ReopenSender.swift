import AppKit
import Darwin

/// Who sent a reopen of the app (`aevt/rapp`), read from the event itself as it arrives, so
/// that what a reopen does is decided before anything is drawn.
///
/// Launch Services sends a reopen as the program that asked for it: the event's sender is
/// that program's process (measured with `open`, whose process the event named, not Launch
/// Services'). A click on a notification's body has the notification daemon, `usernoted`,
/// bring the app to the front through Launch Services ("Bringing app … front for response"
/// is its own message), so the reopen that comes with the click names `usernoted`.
enum ReopenSender: Equatable {
    /// The system's notification daemon: the reopen that comes with a click on a notification.
    case notifications
    /// Another program: the Dock, the Finder, `open`, a script.
    case other
    /// The event does not say, or its sender is gone.
    case unknown

    /// The notification daemon's executable.
    static let notificationDaemon = "/usr/sbin/usernoted"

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
        self = executable == Self.notificationDaemon ? .notifications : .other
    }

    /// The path of a running process's executable; `nil` once it has ended.
    private static func executable(of pid: pid_t) -> String? {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let length = Int(proc_pidpath(pid, &path, UInt32(path.count)))
        guard length > 0 else { return nil }
        return String(decoding: path[..<length].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }
}
