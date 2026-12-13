import Foundation

/// The log's switch and exclusion intervals in order of their start. Other Devices applies to
/// every report, and this Mac's plays also depend on Now Playing.
nonisolated struct ImportBoundaries: Sendable {
    /// A long pass must not read newer local plays than the log covered when
    /// the pass began.
    let observedAt: Date
    private var allDevices: [DateInterval] = []
    private var localPlays: [DateInterval] = []
    private var byApp: [String: [DateInterval]] = [:]
    private var anyApp: [DateInterval] = []

    init(observedAt: Date) {
        self.observedAt = observedAt
    }

    var isEmpty: Bool { allDevices.isEmpty && localPlays.isEmpty && anyApp.isEmpty }

    /// Adjacent spans across launches and overlapping switches make one stretch.
    private static func append(_ interval: DateInterval, to intervals: inout [DateInterval]) {
        if let last = intervals.last, last.end >= interval.start {
            intervals[intervals.count - 1] = DateInterval(start: last.start, end: max(last.end, interval.end))
        } else {
            intervals.append(interval)
        }
    }

    mutating func append(_ interval: DateInterval, forAllDevices: Bool) {
        if forAllDevices { Self.append(interval, to: &allDevices) }
        Self.append(interval, to: &localPlays)
    }

    mutating func append(_ interval: DateInterval, excluding identifier: String) {
        if let app = ExcludedApps.reportedIdentifier(identifier) {
            Self.append(interval, to: &byApp[app, default: []])
        }
        Self.append(interval, to: &anyApp)
    }

    /// A report that omits its app could be from any excluded app.
    func exclusions(of app: ImportedFact.App) -> [DateInterval] {
        switch app {
        case .none: return []
        case .unnamed: return anyApp
        case .named(let id):
            guard let app = ExcludedApps.reportedIdentifier(id) else { return anyApp }
            return byApp[app] ?? []
        }
    }

    /// The log holds every device's states at the start of an ongoing pause. A
    /// switch later in that pause applies when those states are resumed.
    func intervals(forLocalPlay localPlay: Bool, pausedSince pause: Date?) -> [DateInterval] {
        let intervals = localPlay ? localPlays : allDevices
        guard let pause else { return intervals }
        return intervals.filter { $0.start < pause }
    }
}
