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

    /// The switch that turns the source off on its own, for a source the user can turn off.
    /// While it is off the source is neither read nor listened to.
    var recordingSwitch: RecordingSwitch? { get }

    /// Apps that the source leaves out of what it reads. Only a source that reads more of
    /// an app than its readings say takes note; the log itself drops the readings of an
    /// excluded app.
    func setExcludedApps(_ apps: ExcludedApps)

    /// Reads now what only the main thread may read, for a source that has such a state.
    /// Called when the log starts and when the system announced a change of such a state,
    /// before the log is told of it.
    @MainActor func readMainThread()

    /// Every picture waits for this, so it never waits for the main thread, which can hang.
    func read() async -> [StateReading]

    /// Begins listening, for a source that hears of changes as they happen: it calls
    /// `announce` with the kinds of state that changed, and the log reads it at once. Called
    /// when the log begins to be written and when a pause ends.
    func startListening(announcing announce: @escaping @Sendable (Set<String>) -> Void)

    /// Stops listening, when the log stops or is paused.
    func stopListening()
}

nonisolated extension StateSource {
    var readsScreen: Bool { false }

    var recordingSwitch: RecordingSwitch? { nil }

    func setExcludedApps(_ apps: ExcludedApps) {}

    @MainActor func readMainThread() {}

    func startListening(announcing announce: @escaping @Sendable (Set<String>) -> Void) {}

    func stopListening() {}
}
