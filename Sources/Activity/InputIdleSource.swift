import CoreGraphics
import Foundation

/// Reports a stretch without any keyboard or pointer input. It says only that: whether
/// anyone was at the Mac is not something the absence of input can tell.
nonisolated struct InputIdleSource: StateSource {
    static let kind = "noInput"
    /// Shorter stretches are ordinary pauses between inputs and are not recorded.
    static let minimumDuration: TimeInterval = 60

    let kinds: Set<String> = [kind]

    func read() async -> [StateReading] {
        guard let anyInput = CGEventType(rawValue: ~0) else { return [] }
        let seconds = CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: anyInput)
        guard seconds >= Self.minimumDuration else { return [] }
        return [StateReading(kind: Self.kind, began: Date().addingTimeInterval(-seconds))]
    }
}
