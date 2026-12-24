import Foundation

/// Has what was recorded in the last minutes indexed soon, for as long as search is open.
///
/// What is recorded is indexed at background priority, which the system serves only when
/// nothing else wants the processor, and frames at utility priority once they are late
/// (`FrameWorkQueue`). On a busy Mac the newest frames and sounds therefore wait, and a search would not find what was on screen or said a minute ago. While search is
/// open, the frames captured within `reach` are raised to user-initiated priority
/// (`FrameWorkQueue`), those that wait in the library too, and so are the sounds recorded
/// within it (`SpeechIndexer.raise(since:)`); once both are done the words and the vectors of
/// what they said are indexed.
final class RecentIndexing {
    /// How far back the raise reaches: the time between two starts of the work that waits. A
    /// frame older than that has had its turn in that work, which goes through everything
    /// that waits; a younger one has only been tried as it was captured.
    static let reach = WaitingWork.interval

    private let clock: any Clock<Duration>
    private let capture: CaptureController
    private let speech: SpeechIndexer
    private let library: Library
    private let semanticIndex: SemanticIndex
    /// Called when what was said in the last minutes was transcribed after search opened and
    /// no frame waited: a search answered meanwhile lacked it, and `isLacking` did not say so,
    /// since whether a sound holds a window to transcribe is known only once it is read.
    var speechDidIndex: (() -> Void)?
    /// The work begun when search opened; `nil` while search is closed.
    private var work: Task<Void, Never>?
    private var since = Date.distantPast
    /// How many frames waited when search opened, or the most seen waiting since.
    private var mostWaiting = 0
    private var isWorking = false

    init(capture: CaptureController, speech: SpeechIndexer, library: Library, semanticIndex: SemanticIndex, clock: any Clock<Duration>) {
        self.clock = clock
        self.capture = capture
        self.speech = speech
        self.library = library
        self.semanticIndex = semanticIndex
    }

    /// How far the work on the frames of the last minutes has come.
    struct Progress: Equatable {
        /// The share done of the frames that waited.
        let fraction: Double
        /// Whether the frames wait only for their pictures to be looked at: their text is read.
        /// The pictures of a chunk are looked at once it is sealed (`PictureIndexer`), and
        /// opening search seals it, so this is the usual wait of the first seconds.
        let isPicturesOnly: Bool

        init(fraction: Double, isPicturesOnly: Bool) {
            self.fraction = fraction
            self.isPicturesOnly = isPicturesOnly
        }

        /// The progress of `waiting` frames out of the most that waited, at least as many.
        init(waiting: (text: Int, pictures: Int), outOf mostWaiting: Int) {
            fraction = 1 - Double(max(waiting.text, waiting.pictures)) / Double(mostWaiting)
            isPicturesOnly = waiting.text == 0 && waiting.pictures > 0
        }
    }

    #if DEBUG
    /// What the stage has search read of the work in place of the library's own counts.
    var stageProgress: Progress?
    #endif

    /// Whether work on frames of the last minutes is still in progress. A search made
    /// meanwhile may miss what that work indexes.
    var isLacking: Bool {
        #if DEBUG
        if stageProgress != nil { return true }
        #endif
        return isWorking && mostWaiting > 0
    }

    /// Search opened. Does nothing while it is open already.
    func begin() {
        guard work == nil else { return }
        let since = Date.now.addingTimeInterval(-Self.reach)
        self.since = since
        mostWaiting = 0
        isWorking = true
        work = Task(priority: .userInitiated) { [capture, speech, library, semanticIndex] in
            let initial = await capture.framesAwaiting(since: since)
            guard !Task.isCancelled else { return }
            mostWaiting = max(initial.text, initial.pictures)
            async let heard = speech.raise(since: since)
            let done = await capture.raise(since: since)
            let sentenceCount = await heard
            // Retry once while this search is open. An image that never finishes must
            // not keep the panel indexing or doing user-initiated work indefinitely.
            guard !Task.isCancelled else { return }
            if !done {
                let waiting = await capture.framesAwaiting(since: since)
                guard !Task.isCancelled else { return }
                if max(waiting.text, waiting.pictures) > 0 {
                    mostWaiting = max(mostWaiting, waiting.text, waiting.pictures)
                    do { try await clock.sleep(for: FrameRetry.initialDelay) } catch { return }
                    guard !Task.isCancelled else { return }
                    _ = await capture.raise(since: since)
                }
            }
            guard !Task.isCancelled else { return }
            try? await library.indexWords()
            await semanticIndex.indexRecent()
            guard !Task.isCancelled else { return }
            isWorking = false
            if sentenceCount > 0, mostWaiting == 0 { speechDidIndex?() }
        }
    }

    /// Search closed: indexing goes on at background priority.
    func end() {
        guard let work else { return }
        work.cancel()
        self.work = nil
        isWorking = false
        capture.lower()
    }

    /// Returns once the work begun when search opened has ended.
    func settled() async {
        await work?.value
    }

    /// How far the frames that waited when search opened are done, or `nil` when none
    /// waited or the work has ended.
    func progress() async -> Progress? {
        #if DEBUG
        if let stageProgress { return stageProgress }
        #endif
        guard isLacking else { return nil }
        let waiting = await capture.framesAwaiting(since: since)
        guard isLacking else { return nil }
        mostWaiting = max(mostWaiting, waiting.text, waiting.pictures)
        return Progress(waiting: waiting, outOf: mostWaiting)
    }
}
