import AppKit
import CoreMedia
import OSLog
import ScreenCaptureKit

/// One captured image of a display.
nonisolated struct CaptureSample: Sendable {
    let pixelBuffer: CVReadOnlyPixelBuffer
    let displayID: CGDirectDisplayID
    let date: Date
    /// Pixels per point of the display.
    var scale: Double? = nil
}

nonisolated struct CaptureConfiguration: Sendable, Equatable {
    /// Minimum time between two frames of the same display.
    var interval: TimeInterval = 2
    /// Apps whose windows are left out of every frame.
    var excludedBundleIDs: Set<String> = []
}

/// Streams the contents of every display.
///
/// ScreenCaptureKit only delivers a frame when the display's contents changed, so a static
/// screen costs nothing. It also reports which regions changed, and a `ChangeFilter` per
/// display uses that to pass on only frames that differ noticeably from the last one.
actor ScreenRecorder {
    private let sink: @Sendable (CaptureSample) -> Void
    private let onInterruption: @Sendable () -> Void
    private let queue = DispatchQueue(label: "ScreenRecorder.samples", qos: .utility)
    private var streams: [(stream: SCStream, output: StreamOutput)] = []

    /// - Parameters:
    ///   - sink: Receives every noticeably changed frame, on a background queue.
    ///   - onInterruption: Called when the system stops a stream, for example when a display goes away.
    init(sink: @escaping @Sendable (CaptureSample) -> Void, onInterruption: @escaping @Sendable () -> Void) {
        self.sink = sink
        self.onInterruption = onInterruption
    }

    func start(_ configuration: CaptureConfiguration) async throws {
        await stop()
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        // The app's own windows are always left out, so the timeline never records itself.
        // It is matched by process, not bundle identifier, so another copy is not excluded.
        let ownProcessID = ProcessInfo.processInfo.processIdentifier
        let excludedApplications = content.applications.filter {
            $0.processID == ownProcessID || configuration.excludedBundleIDs.contains($0.bundleIdentifier)
        }
        if !excludedApplications.contains(where: { $0.processID == ownProcessID }) {
            // ScreenCaptureKit lists an app only once it has a window. The timeline window is
            // created at launch for this reason; without it this app would record itself.
            Logger(subsystem: "Capture", category: "ScreenRecorder").error("This app is not in the shareable content; its windows will be recorded")
        }
        let menuBarHeights = await Self.menuBarHeights()
        for display in content.displays {
            let filter = SCContentFilter(display: display, excludingApplications: excludedApplications, exceptingWindows: [])
            let streamConfiguration = SCStreamConfiguration()
            streamConfiguration.width = Int(filter.contentRect.width * CGFloat(filter.pointPixelScale))
            streamConfiguration.height = Int(filter.contentRect.height * CGFloat(filter.pointPixelScale))
            streamConfiguration.minimumFrameInterval = CMTime(seconds: configuration.interval, preferredTimescale: 600)
            // The encoder's native format, so frames go from capture to HEVC without conversion.
            streamConfiguration.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            streamConfiguration.colorSpaceName = CGColorSpace.sRGB
            streamConfiguration.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
            streamConfiguration.queueDepth = 3
            streamConfiguration.showsCursor = true
            let menuBarHeight = (menuBarHeights[display.displayID] ?? 0) * CGFloat(filter.pointPixelScale)
            let output = StreamOutput(
                displayID: display.displayID, scale: Double(filter.pointPixelScale), changeFilter: ChangeFilter(menuBarHeight: menuBarHeight),
                sink: sink, onInterruption: onInterruption
            )
            let stream = SCStream(filter: filter, configuration: streamConfiguration, delegate: output)
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: queue)
            try await stream.startCapture()
            streams.append((stream, output))
        }
    }

    /// The height of the menu bar on each display, in points; zero where it is hidden.
    @MainActor
    private static func menuBarHeights() -> [CGDirectDisplayID: CGFloat] {
        var heights: [CGDirectDisplayID: CGFloat] = [:]
        for screen in NSScreen.screens {
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { continue }
            heights[number.uint32Value] = screen.frame.maxY - screen.visibleFrame.maxY
        }
        return heights
    }

    func stop() async {
        let stopping = streams
        streams = []
        for (stream, output) in stopping {
            output.silence()
            try? await stream.stopCapture()
        }
    }
}

private nonisolated final class StreamOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    private let displayID: CGDirectDisplayID
    private let scale: Double
    private let sink: @Sendable (CaptureSample) -> Void
    private let onInterruption: @Sendable () -> Void
    private let isSilenced = OSAllocatedUnfairLock(initialState: false)
    private let changeFilter: OSAllocatedUnfairLock<ChangeFilter>

    init(
        displayID: CGDirectDisplayID,
        scale: Double,
        changeFilter: ChangeFilter,
        sink: @escaping @Sendable (CaptureSample) -> Void,
        onInterruption: @escaping @Sendable () -> Void
    ) {
        self.displayID = displayID
        self.scale = scale
        self.changeFilter = OSAllocatedUnfairLock(initialState: changeFilter)
        self.sink = sink
        self.onInterruption = onInterruption
    }

    /// Stops reporting interruptions, for streams the recorder is stopping on purpose.
    func silence() {
        isSilenced.withLock { $0 = true }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false)
                as? [[SCStreamFrameInfo: Any]],
              let info = attachments.first,
              let rawStatus = info[.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete
        else { return }
        let changedRects = (info[.dirtyRects] as? [NSDictionary])?.compactMap { CGRect(dictionaryRepresentation: $0) }
        guard changeFilter.withLock({ $0.shouldKeepFrame(changedRects: changedRects) }) else { return }
        // The stream hands over a finished frame that nothing writes to again.
        guard sampleBuffer.imageBuffer != nil else { return }
        nonisolated(unsafe) let imageBuffer = sampleBuffer.imageBuffer!
        let pixelBuffer = CVReadOnlyPixelBuffer(unsafeBuffer: imageBuffer)
        sink(CaptureSample(pixelBuffer: pixelBuffer, displayID: displayID, date: Date(), scale: scale))
    }

    func stream(_ stream: SCStream, didStopWithError error: any Error) {
        guard !isSilenced.withLock({ $0 }) else { return }
        Logger(subsystem: "Capture", category: "ScreenRecorder").error("Stream stopped: \(error.localizedDescription)")
        onInterruption()
    }
}
