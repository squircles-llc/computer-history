import Foundation
import Synchronization
import Testing
@testable import App

@MainActor struct LinkOpeningTests {
    /// The moment of a link opened first is found after that of a link opened later: the
    /// later one is shown, and the search for the first is cancelled.
    @Test(.timeLimit(.minutes(1))) func theLinkOpenedLastIsShown() async throws {
        let opening = LinkOpening()
        let hold = TestSuspension()
        defer { hold.release() }
        let first = Date(timeIntervalSinceReferenceDate: 1), second = Date(timeIntervalSinceReferenceDate: 2)
        let wasCancelled = Atomic(false)
        let arrival = AsyncStream.makeStream(of: Void.self)
        var shown: [Date?] = []
        let firstTask = opening.open(find: {
            arrival.continuation.yield()
            await hold.suspendOnce()
            wasCancelled.store(Task.isCancelled, ordering: .relaxed)
            return first
        }) { shown.append(try? $0.get()) }
        var arrivals = arrival.stream.makeAsyncIterator()
        _ = await arrivals.next()
        let secondTask = opening.open(find: { second }) { shown.append(try? $0.get()) }
        await secondTask.value
        hold.release()
        await firstTask.value
        #expect(shown == [second])
        let firstWasCancelled = wasCancelled.load(ordering: .relaxed)
        #expect(firstWasCancelled)
    }
}
