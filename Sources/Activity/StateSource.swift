import Foundation

/// Something whose current state can be read from the system. A source does not remember
/// what it reported before and does not decide when a state began or ended: it says what
/// holds now, and `SpanTracker` turns successive answers into spans.
nonisolated protocol StateSource: Sendable {
    /// The kinds of state this source reports. A read returns every state of these kinds
    /// that holds now, so a kind missing from the answer is a state that has ended.
    var kinds: Set<String> { get }

    func read() async -> [StateReading]
}
