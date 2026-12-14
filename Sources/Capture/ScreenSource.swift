/// The screen as capture asks for it. The app runs with `real`; a test gives its own, so
/// that nothing it makes takes an image of the screen.
nonisolated struct ScreenSource: Sendable {
    /// Lists the displays to take images of, each with the way to take one.
    var displays: @Sendable (CaptureConfiguration) async throws -> [CaptureDisplay]
    /// Whether every display sleeps.
    var areDisplaysAsleep: @Sendable () -> Bool

    /// The Mac's displays, with the senders of notifications read from `biomeStore` and the
    /// notifications on screen asked through `reader`.
    static func real(biomeStore: BiomeStore, reader: AccessibilityReader) -> ScreenSource {
        let senders = NotificationSenders(store: biomeStore)
        return ScreenSource(
            displays: { try await ScreenContent.displays(for: $0, notifications: .reading(through: reader), senders: senders) },
            areDisplaysAsleep: { SessionStateSource.areDisplaysAsleep }
        )
    }
}
