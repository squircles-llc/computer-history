import Foundation

/// Something whose current state can be read from the system. A source does not remember
/// what it reported before and does not decide when a state began or ended: it says what
/// holds now, and `SpanTracker` turns successive answers into spans.
nonisolated protocol StateSource: Sendable {
    /// The kinds of state this source reports. A read returns every state of these kinds
    /// that holds now, so a kind missing from the answer is a state that has ended.
    var kinds: Set<String> { get }

    /// Whether this source reads what the screen shows: windows and what is in them.
    /// Such a source is not read while every display sleeps, since the screen then shows
    /// nothing; its states end when the displays sleep and are read again when they wake.
    var readsScreen: Bool { get }

    func read() async -> [StateReading]
}

nonisolated extension StateSource {
    var readsScreen: Bool { false }
}
