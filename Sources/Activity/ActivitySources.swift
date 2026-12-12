/// What the activity log reads of the Mac. The app runs with `real`; a
/// test gives its own, so that nothing it makes reads other apps' windows or the user's input.
struct ActivitySources {
    /// The lock of the screen and the sleep of the displays and of the Mac.
    var session: SessionStateSource
    /// The windows on screen and which of them is in front (`WindowValue`).
    var windows: any StateSource
    /// Every other state the log keeps from the system.
    var others: [any StateSource]
    /// The ways of reading what plays; given the apps the library says this Mac played from.
    var nowPlaying: (@escaping @Sendable () async -> Set<String>) -> NowPlayingSource.Methods
    /// The user's input in other apps, and what they copy.
    var input: any InputEventSource
    /// What is asked about the Mac when the user does something.
    var inputContext: InputContext

    /// Installed variants that share the same exclusion on another platform.
    var counterparts: @Sendable (String) -> [String] = { _ in [] }

    /// The Mac itself, with the private browser windows that `privateWindows` finds left out.
    static func real(privateWindows: PrivateWindows) -> ActivitySources {
        ActivitySources(
            session: SessionStateSource(
                isScreenLocked: { SessionStateSource.isScreenLocked }, areDisplaysAsleep: { SessionStateSource.areDisplaysAsleep }
            ),
            windows: WindowStateSource(privateWindows: privateWindows),
            others: [
                WindowContentSource(privateWindows: privateWindows), SelectionStateSource(privateWindows: privateWindows), InputIdleSource(),
                AudioStateSource(), CameraStateSource(), SystemStateSource(),
            ],
            nowPlaying: { .real(knownPlayers: $0, privateWindows: privateWindows) },
            input: InputEventMonitor(), inputContext: .real(privateWindows: privateWindows), counterparts: ExcludedApps.counterparts(of:)
        )
    }
}
