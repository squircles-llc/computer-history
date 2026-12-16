@testable import App
import Foundation

extension Library {
    /// Requests the deletion of all that was recorded until now and runs it, as Delete All
    /// Recordings does, without recorders to stop.
    func deleteAll() async -> RecordingsDeletion {
        await request(ofApps: nil)
    }

    /// Requests the deletion of what was recorded of the apps until now and runs it.
    func deleteRecordings(ofApps bundleIDs: Set<String>) async -> RecordingsDeletion {
        await request(ofApps: bundleIDs)
    }

    private func request(ofApps bundleIDs: Set<String>?) async -> RecordingsDeletion {
        do {
            let id = try requestDeletion(ofApps: bundleIDs, at: Date())
            return try await runDeletions()[id] ?? RecordingsDeletion(problem: .recordsNotDeleted)
        } catch {
            return RecordingsDeletion(problem: .notDeleted)
        }
    }

    /// Deletes what was recorded before `cutoff`, as retention does, then what is left of it on
    /// the disk and in the indexes.
    func purge(before cutoff: Date) async -> RecordingsDeletion {
        await runDeletions([], before: cutoff).old
    }

    /// Runs every request that is not done, in one batch.
    func runDeletions(mayDeleteRecordsOfApps: Bool = true) async throws -> [Int64: RecordingsDeletion] {
        await runDeletions(try pendingDeletions(), mayDeleteRecordsOfApps: mayDeleteRecordsOfApps).requests
    }
}
