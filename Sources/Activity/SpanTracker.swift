import Foundation

/// Turns successive readings of the current state into the beginnings and ends of spans.
nonisolated struct SpanTracker: Sendable {
    enum Change: Sendable, Equatable {
        case begin(StateReading)
        case end(StateReading)
    }

    /// The states that hold as of the last update.
    private(set) var open: Set<StateReading> = []

    /// Takes in what holds now for `kinds`, and returns what ended and what began since
    /// the last update, ends first. States of other kinds are left as they are.
    mutating func update(to readings: [StateReading], kinds: Set<String>) -> [Change] {
        let current = Set(readings.filter { kinds.contains($0.kind) })
        let ended = open.filter { kinds.contains($0.kind) && !current.contains($0) }
        let begun = current.subtracting(open)
        open.subtract(ended)
        open.formUnion(begun)
        // A stable order keeps rows in the same order from run to run.
        func ordered(_ readings: Set<StateReading>) -> [StateReading] {
            readings.sorted { ($0.kind, $0.identifier ?? "", $0.value) < ($1.kind, $1.identifier ?? "", $1.value) }
        }
        return ordered(ended).map(Change.end) + ordered(begun).map(Change.begin)
    }

    /// Forgets every state, as after the rows they stand for were closed or deleted.
    mutating func reset() {
        open = []
    }
}
