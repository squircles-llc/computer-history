import CoreVideo
import Foundation
import Synchronization
import Testing
@testable import App

/// Measures how long work that the user waits for waits on the work it depends on while
/// every core of the Mac is busy with work of default priority: the seal that opening the
/// overlay waits for, the first results of a search, and quitting. Runs only when
/// `TEST_RUNNER_LOAD_MEASUREMENT_RUNS` says how many times to measure each; with
/// `TEST_RUNNER_LOAD_MEASUREMENT_OUTPUT` it adds the times, in milliseconds, to that file.
/// The load is a thread of default priority for each core, or as many as
/// `TEST_RUNNER_LOAD_MEASUREMENT_THREADS` says (0 for a load made outside the test).
@Suite(.temporaryFolder, .enabled(if: ProcessInfo.processInfo.environment["LOAD_MEASUREMENT_RUNS"] != nil))
struct WaitsUnderLoadTests {
    nonisolated static var runs: Int { Int(ProcessInfo.processInfo.environment["LOAD_MEASUREMENT_RUNS"] ?? "") ?? 0 }

    /// Reads a frame's lines after a fixed amount of work on the processor, as text
    /// recognition does, and stops when it is cancelled.
    private struct WorkingReader: TextReader {
        var provenance: String { "working-reader" }
        func prepare() async throws {}
        func read(_ pixelBuffer: CVReadOnlyPixelBuffer, after earlier: FrameText?, noise: UInt8, limit: TimeLimit.Bound) async throws -> FrameText {
            for _ in 0..<30 {
                try Task.checkCancellation()
                Load.work(milliseconds: 10)
            }
            return FrameText(content: FrameContent(lines: TestImages.lines(of: pixelBuffer) ?? []), record: nil)
        }
    }

    /// A state that takes some work to read, as the windows on screen do.
    private struct WorkingSource: StateSource {
        let kinds: Set<String> = ["test"]
        func setExcludedBundleIDs(_ bundleIDs: Set<String>) {}
        func read() async -> [StateReading] {
            Load.work(milliseconds: 20)
            return [StateReading(kind: "test", identifier: "one", value: ["name": "One"])]
        }
    }

    /// Threads of default priority, one for each core, that keep the processors busy.
    private final class Load: Sendable {
        private let isRunning = Atomic(true)
        private let stopped = DispatchGroup()

        init() {
            let count = Int(ProcessInfo.processInfo.environment["LOAD_MEASUREMENT_THREADS"] ?? "") ?? ProcessInfo.processInfo.activeProcessorCount
            for _ in 0..<count {
                stopped.enter()
                let thread = Thread { [self] in
                    while isRunning.load(ordering: .relaxed) { Self.work(milliseconds: 1) }
                    stopped.leave()
                }
                thread.qualityOfService = .default
                thread.start()
            }
        }

        func stop() {
            isRunning.store(false, ordering: .relaxed)
            stopped.wait()
        }

        /// Keeps the processor busy until the calling thread has had `milliseconds` of it.
        static func work(milliseconds: Int) {
            let end = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) + UInt64(milliseconds) * 1_000_000
            var x: UInt64 = 1
            while clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) < end {
                for i in 0..<1000 { x = x &* 6364136223846793005 &+ UInt64(i) }
            }
            if x == 0 { print("") }
        }
    }

    /// The parts that the waits go through, with frames captured and waiting to be read.
    private struct Scene {
        let library: Library
        let indexer: TextIndexer
        let pipeline: CapturePipeline
        let activity: ActivityRecorder

        init(folder: URL) async throws {
            library = try Library(location: LibraryLocation(directory: folder))
            let library = library
            indexer = TextIndexer(library: library, clock: ContinuousClock(), reader: WorkingReader())
            pipeline = CapturePipeline(library: library, indexer: indexer, seeds: try await library.identifierSeeds()) { date in
                try? await library.frontWindow(bundleID: "com.example.editor", appName: "Editor", title: "Untitled", at: date)
            }
            activity = ActivityRecorder(
                library: library, sources: [WorkingSource()], device: DeviceIdentity(identifier: "TEST", model: "Test1,1"), clock: ContinuousClock()
            ) { false }
            activity.start()
        }

        /// Gives the pipeline as many frames as it holds, and the activity log some reads.
        func capture(_ count: Int, at start: Date) {
            for index in 0..<count {
                pipeline.submit(CaptureSample(
                    pixelBuffer: TestImages.pixelBuffer(lines: ["Quarterly budget review \(index)", "Marketing spend rose"]),
                    displayID: 1, date: start.addingTimeInterval(Double(index) * 2)
                ))
                activity.refresh()
            }
        }
    }

    /// The time `work` takes, in milliseconds, run as a task of user-initiated priority.
    private func time(_ work: @escaping @Sendable () async throws -> Void) async throws -> Double {
        try await Task(priority: .userInitiated) {
            let start = ContinuousClock.now
            try await work()
            let elapsed = ContinuousClock.now - start
            return Double(elapsed.components.seconds) * 1000 + Double(elapsed.components.attoseconds) / 1e15
        }.value
    }

    @Test(.timeLimit(.minutes(30))) func waitsWhileEveryCoreIsBusy() async throws {
        var lines: [String] = []
        for run in 0..<Self.runs {
            let scene = try await Scene(folder: TemporaryFolder.current.appending(path: "Run\(run)"))
            // Frames read and in the index before the load, for the search.
            scene.capture(4, at: Date(timeIntervalSinceNow: -600))
            await scene.pipeline.seal()
            await scene.indexer.drain()
            await scene.activity.drain()

            let load = Load()
            try await Task.sleep(for: .milliseconds(200))
            // Opening the overlay waits for the frames captured so far to be sealed.
            scene.capture(4, at: Date(timeIntervalSinceNow: -60))
            let seal = try await time { await scene.pipeline.seal() }
            // A search while frames wait to be read.
            scene.capture(4, at: Date(timeIntervalSinceNow: -30))
            let search = try await time {
                let results = try await scene.library.search(SearchQuery(text: "budget"))
                #expect(!results.isEmpty)
            }
            // Quitting, as the app does: capture ends, the log stops, the frame in work is
            // stopped, the library closes.
            scene.capture(4, at: Date(timeIntervalSinceNow: -10))
            let parts = Mutex<[Double]>([])
            let quit = try await time {
                var last = ContinuousClock.now
                func lap() {
                    let now = ContinuousClock.now
                    parts.withLock { $0.append(Double((now - last).components.attoseconds) / 1e15 + Double((now - last).components.seconds) * 1000) }
                    last = now
                }
                await scene.pipeline.seal()
                scene.indexer.giveUpWaitingFrames()
                lap()
                await scene.activity.stop()
                lap()
                await scene.indexer.drain()
                lap()
                try await scene.library.close()
                lap()
            }
            load.stop()
            let laps = parts.withLock { $0 }.map { String(format: "%.0f", $0) }.joined(separator: "/")
            let line = String(format: "seal %.0f search %.0f quit %.0f", seal, search, quit) + " (seal/log/frame/close \(laps))"
            print("WaitsUnderLoad: \(line)")
            lines.append(line)
        }
        if let output = ProcessInfo.processInfo.environment["LOAD_MEASUREMENT_OUTPUT"] {
            let url = URL(fileURLWithPath: output)
            if !FileManager.default.fileExists(atPath: output) { FileManager.default.createFile(atPath: output, contents: nil) }
            let handle = try FileHandle(forWritingTo: url)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(lines.map { $0 + "\n" }.joined().utf8))
            try handle.close()
        }
    }
}
