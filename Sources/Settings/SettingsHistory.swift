/// The places of Settings the user opened, in order, and which of them is shown: what Back
/// and Forward go through.
nonisolated struct SettingsHistory: Sendable {
    private(set) var places: [SettingsDestination] = []
    /// The place shown; -1 before the first.
    private(set) var position = -1

    var current: SettingsDestination? { places.indices.contains(position) ? places[position] : nil }
    var canGoBack: Bool { position > 0 }
    var canGoForward: Bool { position < places.count - 1 }
    /// The places Back leads to, the nearest first.
    var backList: [SettingsDestination] { position > 0 ? Array(places[..<position].reversed()) : [] }
    /// The places Forward leads to, the nearest first.
    var forwardList: [SettingsDestination] { canGoForward ? Array(places[(position + 1)...]) : [] }

    /// Makes `place` the one shown, after the present one; what Forward led to is dropped.
    /// Opening the place already shown changes nothing.
    mutating func visit(_ place: SettingsDestination) {
        guard place != current else { return }
        places.removeSubrange((position + 1)...)
        places.append(place)
        position += 1
    }

    /// Goes `steps` places forward, or back for a negative number, and gives the place
    /// reached; `nil`, and no move, when there are not that many.
    mutating func go(_ steps: Int) -> SettingsDestination? {
        guard steps != 0, places.indices.contains(position + steps) else { return nil }
        position += steps
        return places[position]
    }
}
