import AppKit

/// Where the system announces what changed on the Mac. The app listens to `real`; a test
/// gives centres of its own, so that what it makes hears only what the test posts.
struct SystemAnnouncements {
    /// Where AppKit announces a change of the displays' arrangement.
    var application: NotificationCenter
    /// Where the workspace announces sleep and wake, and apps that launch, quit and come to the front.
    var workspace: NotificationCenter
    /// Where other processes announce: the lock of the screen and the keyboard's input source.
    var distributed: NotificationCenter

    static var real: SystemAnnouncements {
        SystemAnnouncements(
            application: .default, workspace: NSWorkspace.shared.notificationCenter, distributed: DistributedNotificationCenter.default()
        )
    }
}
