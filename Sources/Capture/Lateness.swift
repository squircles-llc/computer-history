/// When the indexing of what was just recorded is late.
///
/// It runs at background priority, where it costs least and the user's work never feels it.
/// But the system serves that priority on the efficiency cores alone, and other background
/// work, such as Spotlight's when a disk is indexed, can fill them for hours. What has waited
/// for longer than `patience` is therefore done at utility priority, where the system also
/// offers the performance cores and still serves the user's work first.
nonisolated enum Lateness {
    static let patience: Duration = .seconds(300)
}

nonisolated extension Task where Success == Void, Failure == Never {
    /// Raises the task to utility priority when it has not ended `Lateness.patience` from now,
    /// and with it the work it waits for.
    func raiseWhenLate(on clock: some Clock<Duration>) {
        Task<Void, Never>(priority: .utility) {
            try? await clock.sleep(for: Lateness.patience)
            escalatePriority(to: .utility)
        }
    }
}
