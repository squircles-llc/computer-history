import Foundation

/// The log's switch intervals in order of their start. Other Devices applies to
/// every report, and this Mac's plays also depend on Now Playing.
nonisolated struct ImportSwitches: Sendable {
    /// A long pass must not read newer local plays than the log covered when
    /// the pass began.
    let observedAt: Date
    private var allDevices: [DateInterval] = []
    private var localPlays: [DateInterval] = []

    init(observedAt: Date) {
        self.observedAt = observedAt
    }

    var isEmpty: Bool { localPlays.isEmpty }

    /// Adjacent spans across launches and overlapping switches make one stretch.
    mutating func append(_ interval: DateInterval, forAllDevices: Bool) {
        func append(to intervals: inout [DateInterval]) {
            if let last = intervals.last, last.end >= interval.start {
                intervals[intervals.count - 1] = DateInterval(start: last.start, end: max(last.end, interval.end))
            } else {
                intervals.append(interval)
            }
        }
        if forAllDevices { append(to: &allDevices) }
        append(to: &localPlays)
    }

    /// The log holds the imported states at the start of an ongoing pause. A
    /// switch later in that pause applies when those states are resumed.
    func intervals(forLocalPlay localPlay: Bool, pausedSince pause: Date?) -> [DateInterval] {
        let intervals = localPlay ? localPlays : allDevices
        guard let pause else { return intervals }
        return intervals.filter { $0.start < pause }
    }
}
