import Foundation

/// Has what was recorded in the last minutes indexed soon, for as long as search is open.
///
/// All indexing of what is recorded runs at background priority, which the system serves only
/// when nothing else wants the processor. On a busy Mac the newest frames and sounds therefore
/// wait, and a search would not find what was on screen or said a minute ago. While search is
/// open, the frames captured within `reach` are raised to user-initiated priority
/// (`FrameWorkQueue`), those that wait in the library too, and so are the sounds recorded
/// within it (`SpeechIndexer.raise(since:)`); once both are done the words and the vectors of
/// what they said are indexed.
final class RecentIndexing {
    /// How far back the raise reaches: the time between two starts of the work that waits. A
    /// frame older than that has had its turn in that work, which goes through everything
    /// that waits; a younger one has only been tried as it was captured.
    static let reach = WaitingWork.interval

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

    init(capture: CaptureController, speech: SpeechIndexer, library: Library, semanticIndex: SemanticIndex) {
        self.capture = capture
        self.speech = speech
        self.library = library
        self.semanticIndex = semanticIndex
    }

    /// Whether frames of the last minutes waited when search opened and what they hold is
    /// not all indexed yet: a search made now is answered without it.
    var isLacking: Bool { isWorking && mostWaiting > 0 }

    /// Search opened. Does nothing while it is open already.
    func begin() {
        guard work == nil else { return }
        let since = Date.now.addingTimeInterval(-Self.reach)
        self.since = since
        mostWaiting = 0
        isWorking = true
        work = Task(priority: .userInitiated) { [capture, speech, library, semanticIndex] in
            mostWaiting = await capture.framesAwaiting(since: since)
            async let heard = speech.raise(since: since)
            _ = await capture.raise(since: since)
            let sentenceCount = await heard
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

    /// The share done of the frames that waited when search opened, or `nil` when none
    /// waited or what they hold is all indexed.
    func progress() async -> Double? {
        guard isLacking else { return nil }
        let waiting = await capture.framesAwaiting(since: since)
        guard isLacking else { return nil }
        mostWaiting = max(mostWaiting, waiting)
        return 1 - Double(waiting) / Double(mostWaiting)
    }
}
