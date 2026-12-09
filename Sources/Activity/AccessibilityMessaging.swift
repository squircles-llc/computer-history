import ApplicationServices

/// How long this process waits for another app to answer an accessibility message.
///
/// A timeout set on an element holds for messages to that element alone: one set on an
/// app's element does not reach the app's windows or anything inside them. Only the
/// timeout of the system-wide element holds for every element of this process, so there is
/// one, set here, and a call that is known to take longer sets its own on its element.
nonisolated enum AccessibilityMessaging {
    /// For every message that is not given its own timeout. An app answers a question
    /// about one element in well under a millisecond; one that takes this long is hung.
    static let timeout: Float = 0.25
    /// For the one message that asks a page for all of its elements, which takes up to a
    /// tenth of a second on a large page.
    static let searchTimeout: Float = 1

    private static let applied: Void = {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), timeout)
    }()

    /// Puts the timeout in force. Called by everything that sends accessibility messages,
    /// before its first message.
    static func prepare() {
        applied
    }
}
