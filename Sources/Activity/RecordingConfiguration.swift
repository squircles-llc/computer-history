import Foundation
import os

/// The choices in force when work arrived. The revision distinguishes two identical
/// configurations with a disabled interval between them.
nonisolated struct RecordingConfiguration: Sendable {
    private(set) var revision = 0
    private(set) var isPaused = false
    private(set) var excludedBundleIDs: Set<String> = []
    private(set) var turnedOff: Set<RecordingSwitch> = []
    /// Bumped whenever the excluded apps are worked out again: for other apps, or because
    /// an app's counterparts changed (`AppCounterparts`).
    private(set) var exclusionsRevision = 0
    private var resolveApps: @Sendable () -> ExcludedApps = { .none }
    var excludedApps: ExcludedApps { resolveApps() }
    private var lastPause = 0
    private var lastStop: [RecordingSwitch: Int] = [:]

    mutating func update(
        isPaused: Bool, excludedBundleIDs: Set<String>, turnedOff: Set<RecordingSwitch>,
        counterparts: @escaping @Sendable (String) -> [String]?, counterpartsChanged: Bool = false
    ) -> Bool {
        guard counterpartsChanged || isPaused != self.isPaused || excludedBundleIDs != self.excludedBundleIDs || turnedOff != self.turnedOff
        else { return false }
        revision += 1
        if isPaused { lastPause = revision }
        for source in turnedOff.subtracting(self.turnedOff) { lastStop[source] = revision }
        self.isPaused = isPaused
        if counterpartsChanged || excludedBundleIDs != self.excludedBundleIDs {
            exclusionsRevision += 1
            // Reading installed bundles must wait until every producer has
            // retired its old configuration. All copies share the same lookup.
            let resolved = OSAllocatedUnfairLock(initialState: Optional<ExcludedApps>.none)
            resolveApps = {
                resolved.withLock { apps in
                    if let apps { return apps }
                    let result = ExcludedApps(excludedBundleIDs, counterparts: counterparts)
                    apps = result
                    return result
                }
            }
            self.excludedBundleIDs = excludedBundleIDs
        }
        self.turnedOff = turnedOff
        return true
    }

    /// Whether the source could record throughout a read, including across suspensions.
    func allows(_ source: RecordingSwitch?, since earlier: RecordingConfiguration) -> Bool {
        guard !earlier.isPaused, lastPause <= earlier.revision else { return false }
        guard let source else { return true }
        return !earlier.turnedOff.contains(source) && lastStop[source, default: 0] <= earlier.revision
    }
}
