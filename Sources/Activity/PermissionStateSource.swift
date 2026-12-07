import ApplicationServices
import CoreGraphics

/// Reports what cannot be recorded because the user has not given a permission. Each is
/// a span of the kind that says a source was not available, so that a stretch without,
/// say, typed text reads as "not allowed to see" and not as "nothing was typed".
nonisolated struct PermissionStateSource: StateSource {
    /// What the Accessibility permission gives: keys, typed text, the element under a
    /// click, and the address of the page in a browser.
    static let accessibilityIdentifier = "accessibility"
    /// The picture of the screen and the titles of windows.
    static let screenIdentifier = "screen"

    private struct Value: Encodable {
        let reason = "permissionMissing"
    }

    let kinds: Set<String> = [SpanRecord.unavailableKind]

    func read() async -> [StateReading] {
        var readings: [StateReading] = []
        if !AXIsProcessTrusted() {
            readings.append(StateReading(kind: SpanRecord.unavailableKind, identifier: Self.accessibilityIdentifier, value: Value()))
        }
        if !CGPreflightScreenCaptureAccess() {
            readings.append(StateReading(kind: SpanRecord.unavailableKind, identifier: Self.screenIdentifier, value: Value()))
        }
        return readings
    }
}
