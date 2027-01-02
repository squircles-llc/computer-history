import Foundation
/// What the activity log reads of the Mac. The app runs with `real(reader:)`; a
/// test gives its own, so that nothing it makes reads other apps' windows or the user's input.
struct ActivitySources {
    /// The lock of the screen and the sleep of the displays and of the Mac.
    var session: SessionStateSource
    /// The windows on screen and which of them is in front (`WindowValue`).
    var windows: any StateSource
    /// Every other state the log keeps from the system.
    var others: [any StateSource]
    /// The ways of reading what plays.
    var nowPlaying: NowPlayingSource.Methods
    /// The user's input in other apps, and what they copy.
    var input: any InputEventSource
    /// What is asked about the Mac when the user does something.
    var inputContext: InputContext

    /// Installed variants that share the same exclusion on another platform.
    var counterparts: @Sendable (String) -> [String]? = { _ in [] }

    /// The version an app's bundle declares. Reading the bundle can wait without end on a
    /// volume that does not answer.
    var applicationVersion: @Sendable (URL) -> String? = { url in
        Bundle(url: url)?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    }

    /// The Mac itself, with other apps asked through `reader`.
    static func real(reader: AccessibilityReader) -> ActivitySources {
        ActivitySources(
            session: SessionStateSource(
                isScreenLocked: { SessionStateSource.isScreenLocked }, areDisplaysAsleep: { SessionStateSource.areDisplaysAsleep }
            ),
            windows: WindowStateSource(reader: reader),
            others: [
                WindowContentSource(reader: reader), SelectionStateSource(reader: reader), InputIdleSource(),
                AudioStateSource(), CameraStateSource(), SystemStateSource(),
            ],
            nowPlaying: .real,
            input: InputEventMonitor(), inputContext: .real(reader: reader), counterparts: ExcludedApps.counterparts(of:)
        )
    }
}
