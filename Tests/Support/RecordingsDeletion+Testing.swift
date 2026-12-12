@testable import App

extension RecordingsDeletion {
    /// A fixture that assumes the deletion finished must surface any partial failure.
    func requireComplete() throws {
        if !isComplete { throw self }
    }
}
