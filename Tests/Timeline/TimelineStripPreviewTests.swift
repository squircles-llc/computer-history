import AppKit
import Testing
@testable import App

/// Renders the timeline strip to image files so its look can be reviewed without driving
/// the app. Does nothing unless `PREVIEW_DIRECTORY` names a folder to write into
/// (pass it to `xcodebuild` as `TEST_RUNNER_PREVIEW_DIRECTORY`).
@Suite @MainActor struct TimelineStripPreviewTests {
    @Test(.timeLimit(.minutes(1))) func renderPreviews() async throws {
        guard let directory = ProcessInfo.processInfo.environment["PREVIEW_DIRECTORY"] else { return }
        let start = Date(timeIntervalSinceReferenceDate: 0)
        let apps = ["com.apple.Safari", "com.apple.finder", "com.apple.mail", "com.apple.Notes", "com.apple.dt.Xcode"]
        var windows: [FrontWindowRecord] = []
        var time: TimeInterval = 0
        for (index, duration) in [40.0, 12, 25, 6, 30, 18, 22, 9].enumerated() {
            let bundleID = apps[index % apps.count]
            windows.append(frontWindow(
                id: Int64(index), bundleID: bundleID, appName: bundleID, windowTitle: nil, url: nil, displayID: 1,
                startDate: start.addingTimeInterval(time), endDate: start.addingTimeInterval(time + duration)
            ))
            // A pause in recording after the fifth session.
            time += duration + (index == 4 ? 300 : 0)
        }
        let strip = TimelineStripView(frame: NSRect(x: 0, y: 0, width: 900, height: 44), motion: .test)
        strip.layout = TimelineLayout(windows: windows, now: start.addingTimeInterval(time))
        strip.pointsPerSecond = 2
        strip.markerOffsets = [70, 430]
        strip.playheadOffset = 190

        // Each backing is drawn under its own appearance, whatever the system is set to,
        // the way glass gives its content a light or dark appearance to match.
        let variants: [(String, NSColor, NSAppearance.Name)] = [
            ("light", NSColor(white: 0.91, alpha: 1), .aqua), ("dark", NSColor(white: 0.22, alpha: 1), .darkAqua),
        ]
        func write(_ name: String, _ background: NSColor, _ appearanceName: NSAppearance.Name) throws {
            let appearance = try #require(NSAppearance(named: appearanceName))
            strip.appearance = appearance
            let scale = 3
            let bitmap = try #require(NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: 900 * scale, pixelsHigh: 44 * scale, bitsPerSample: 8, samplesPerPixel: 4,
                hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
            ))
            bitmap.size = strip.bounds.size
            let context = try #require(NSGraphicsContext(bitmapImageRep: bitmap))
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            appearance.performAsCurrentDrawingAppearance {
                background.setFill()
                strip.bounds.fill()
                strip.displayIgnoringOpacity(strip.bounds, in: NSGraphicsContext.current!)
            }
            NSGraphicsContext.restoreGraphicsState()
            let data = try #require(bitmap.representation(using: .png, properties: [:]))
            try data.write(to: URL(fileURLWithPath: directory).appending(path: "strip-\(name).png"))
        }
        for (name, background, appearanceName) in variants {
            try write(name, background, appearanceName)
        }

        // Scrubbing forward: each image is one frame of the playhead moving on, so the
        // last shows the wake of raised ticks behind it.
        for step in 0..<12 {
            strip.playheadOffset = 190 + Double(step) * 4
            try write("wake", variants[1].1, variants[1].2)
            try await Task.sleep(for: .milliseconds(16))
        }
    }
}
