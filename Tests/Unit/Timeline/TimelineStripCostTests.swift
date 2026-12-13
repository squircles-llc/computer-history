import AppKit
import Testing
@testable import App

/// What the timeline costs the main thread as time passes at Now, at a jump
/// across a pause and at each step of a zoom, zoomed out so that a screen holds most of a
/// day of short sessions. Prints the median of each; it measures and does not judge, so it
/// runs only when `STRIP_MEASUREMENT_RUNS` says how many times. Run it in a Release build.
@MainActor @Suite(.enabled(if: ProcessInfo.processInfo.environment["STRIP_MEASUREMENT_RUNS"] != nil), .temporaryFolder)
struct TimelineStripCostTests {
    nonisolated static var runs: Int { Int(ProcessInfo.processInfo.environment["STRIP_MEASUREMENT_RUNS"] ?? "") ?? 0 }

    private static let apps = ["com.apple.finder", "com.apple.Safari", "com.apple.mail", "com.apple.Notes", "com.apple.Terminal", "com.apple.dt.Xcode"]

    /// A catalog in which each of the six apps has an icon of its own color, as installed
    /// apps have, so that the bars have six tints.
    private func makeCatalog() async throws -> AppCatalog {
        var installed: [String: AppCatalog.SystemApplication] = [:]
        for (index, bundleID) in Self.apps.enumerated() {
            let hue = CGFloat(index) / CGFloat(Self.apps.count)
            let image = NSImage(size: NSSize(width: 64, height: 64), flipped: false) { rect in
                NSColor(colorSpace: .sRGB, hue: hue, saturation: 0.8, brightness: 0.9, alpha: 1).setFill()
                rect.fill()
                return true
            }
            installed[bundleID.lowercased()] = AppCatalog.SystemApplication(name: bundleID, icon: image, defaultIcon: nil)
        }
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library")))
        let catalog = AppCatalog()
        await catalog.restore(from: library, sources: AppCatalog.Sources(
            installed: { [installed] in installed[$0.lowercased()] }, otherDevices: { _ in nil }, store: { _ in nil },
            installedApplications: { [] }, runningApplications: { [] }, applicationAt: { _ in nil }, systemIcon: { _, _ in nil }
        ))
        return catalog
    }

    /// 18 hours of sessions of 20 s to 5 min among six apps, a pause of 6 h, and 18 hours
    /// more, in a strip as wide as a 5K display's points. The pause is wider than the
    /// stretch laid out beyond the view, so a jump across it lays the bars out again.
    private func makeStrip(recordingIn library: Library? = nil) async throws -> (TimelineStripView, NSWindow, pause: ClosedRange<TimeInterval>) {
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let apps = Self.apps
        var random = SystemRandomNumberGenerator.Seeded(seed: 7)
        var windows: [FrontWindowRecord] = []
        let pause = 64_800.0...(64_800 + 21_600)
        for range in [0.0...pause.lowerBound, pause.upperBound...(pause.upperBound + 64_800)] {
            var time = range.lowerBound
            while time < range.upperBound {
                let end = min(time + Double(random.next() % 280 + 20), range.upperBound)
                windows.append(frontWindow(
                    id: Int64(windows.count + 1), bundleID: apps[Int(random.next() % 6)], appName: "App", windowTitle: nil, url: nil,
                    displayID: 1, startDate: start.addingTimeInterval(time),
                    endDate: library != nil && end == pause.upperBound + 64_800 ? nil : start.addingTimeInterval(end)
                ))
                time = end
            }
        }
        if let library, let last = windows.last { try await library.insert(last) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 2560, height: 44), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let strip = TimelineStripView(frame: NSRect(x: 0, y: 0, width: 2560, height: 44), motion: .test)
        window.contentView?.addSubview(strip)
        strip.subviews.compactMap { $0 as? TimelineTrackView }[0].catalog = try await makeCatalog()
        strip.layout = TimelineLayout(windows: windows, now: start.addingTimeInterval(pause.upperBound + 64_800))
        strip.pointsPerSecond = 0.047
        strip.playheadOffset = pause.lowerBound
        return (strip, window, pause)
    }

    /// The parts of what a change costs, in milliseconds: the change itself, the track's
    /// layout of what it shows (which a display on screen asks for), AppKit's layout pass,
    /// the display and the commit.
    private struct Cost {
        var change = 0.0, track = 0.0, layoutPass = 0.0, display = 0.0
        var total: Double { change + track + layoutPass + display }
    }

    private static func milliseconds(_ body: () -> Void) -> Double {
        let start = ContinuousClock.now
        body()
        let elapsed = ContinuousClock.now - start
        return Double(elapsed.components.attoseconds) / 1e15 + Double(elapsed.components.seconds) * 1000
    }

    /// Makes a change, and lays out and draws what changed as the display after it does.
    private func measure(_ window: NSWindow, _ track: TimelineTrackView, _ change: () -> Void) -> Cost {
        var cost = Cost()
        cost.change = Self.milliseconds(change)
        cost.track = Self.milliseconds { track.layoutContentIfNeeded() }
        cost.layoutPass = Self.milliseconds { window.contentView?.layoutSubtreeIfNeeded() }
        cost.display = Self.milliseconds {
            window.contentView?.displayIfNeeded()
            CATransaction.flush()
        }
        return cost
    }

    /// Waits until the bars are drawn as the user sees them, as the overlay does before it
    /// is ordered in.
    private func awaitBars(_ window: NSWindow, _ track: TimelineTrackView) async throws {
        await track.barsMade()
        let glass = try #require(track.subviews.first?.subviews.compactMap { $0 as? TimelineBarGlass }.first)
        let tints = Set(glass.bars.map(\.tint)).count
        #expect(tints == Self.apps.count)
        if glass.usesElements { #expect(glass.elementTints.count == tints) }
        print("STRIP bars drawn as \(glass.usesElements ? "elements of the system's glass" : "SwiftUI shapes"): \(glass.bars.count) bars in \(tints) tints, \(glass.elementCounts.shapes) elements")
    }

    private func report(_ name: String, _ costs: [Cost]) {
        func median(_ values: [Double]) -> String { String(format: "%.2f", values.sorted()[values.count / 2]) }
        print("STRIP \(name), \(costs.count) times, median ms: total \(median(costs.map(\.total))) (change \(median(costs.map(\.change))), track \(median(costs.map(\.track))), layout pass \(median(costs.map(\.layoutPass))), display \(median(costs.map(\.display)))), max total \(String(format: "%.2f", costs.map(\.total).max() ?? 0))")
    }

    /// Each sample starts when the new layout reaches the main thread. The recording
    /// keeps growing at Now, first at the usual zoom and then with most of a day in view.
    @Test(.timeLimit(.minutes(5))) func timePassingAtNow() async throws {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Recording")))
        let (strip, window, _) = try await makeStrip(recordingIn: library)
        defer { window.close() }
        let track = try #require(strip.subviews.compactMap { $0 as? TimelineTrackView }.first)
        for zoom in [8.0, 0.047] {
            strip.pointsPerSecond = zoom
            strip.playheadOffset = strip.layout.duration
            await track.barsMade()
            _ = measure(window, track) {}
            var costs: [Cost] = []
            for _ in 0..<Self.runs {
                let next = try await TimelineLayout.load(
                    from: library, since: strip.layout.start, through: strip.layout.end + 1, extending: strip.layout
                )
                try #require(next.extendedFrom == strip.layout.end)
                costs.append(measure(window, track) {
                    strip.setLayout(next, followingPresent: true)
                })
            }
            #expect(abs(strip.playheadOffset - strip.layout.duration) < 0.001)
            report("second at Now, \(zoom) points per second", costs)
        }
    }

    @Test(.timeLimit(.minutes(5))) func aJumpAcrossAPause() async throws {
        let (strip, window, pause) = try await makeStrip()
        defer { window.close() }
        let track = strip.subviews.compactMap { $0 as? TimelineTrackView }[0]
        try await awaitBars(window, track)
        _ = measure(window, track) {}
        let glass = try #require(track.subviews.first?.subviews.compactMap { $0 as? TimelineBarGlass }.first)
        let before = glass.bars
        var costs: [Cost] = []
        for run in 0..<(Self.runs * 2) {
            costs.append(measure(window, track) { strip.skip(to: run.isMultiple(of: 2) ? pause.upperBound : pause.lowerBound) })
            // The jump laid the bars out again.
            if run == 0 { #expect(glass.bars != before) }
        }
        report("jump across the pause", costs)
    }

    @Test(.timeLimit(.minutes(5))) func aZoom() async throws {
        let (strip, window, _) = try await makeStrip()
        defer { window.close() }
        let track = strip.subviews.compactMap { $0 as? TimelineTrackView }[0]
        try await awaitBars(window, track)
        _ = measure(window, track) {}
        var costs: [Cost] = []
        let seconds = Double(ProcessInfo.processInfo.environment["STRIP_MEASUREMENT_SECONDS"] ?? "") ?? 0
        let until = Date().addingTimeInterval(seconds)
        for run in 0... {
            guard run < Self.runs || Date() < until else { break }
            // Out and back in by the slider's steps, a tenth of a doubling each.
            for step in Array(repeating: -0.1, count: 10) + Array(repeating: 0.1, count: 10) {
                costs.append(measure(window, track) { strip.pointsPerSecond *= CGFloat(pow(2, step)) })
            }
        }
        report("zoom step", costs)
    }
}

private extension SystemRandomNumberGenerator {
    /// A generator that gives the same numbers every run (SplitMix64).
    struct Seeded: RandomNumberGenerator {
        var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }
}
