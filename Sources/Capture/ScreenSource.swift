/// The screen as capture asks for it. The app runs with `real`; a test gives its own, so
/// that nothing it makes takes an image of the screen.
nonisolated struct ScreenSource: Sendable {
    /// Lists the displays to take images of, each with the way to take one.
    var displays: @Sendable (CaptureConfiguration) async throws -> [CaptureDisplay]
    /// Whether every display sleeps.
    var areDisplaysAsleep: @Sendable () -> Bool

    /// The Mac's displays, with the private windows that `privateWindows` finds left out, and
    /// the senders of notifications read from `biomeStore`.
    static func real(privateWindows: PrivateWindows, biomeStore: BiomeStore) -> ScreenSource {
        let senders = NotificationSenders(store: biomeStore)
        return ScreenSource(
            displays: { try await ScreenContent.displays(for: $0, privateWindows: privateWindows, notifications: .real, senders: senders) },
            areDisplaysAsleep: { SessionStateSource.areDisplaysAsleep }
        )
    }
}
