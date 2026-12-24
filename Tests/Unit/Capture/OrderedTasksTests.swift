import Synchronization
import Testing
@testable import App

/// Work done in order, and the priority it is done at: its own, and that of whoever waits
/// for it. Each test learns of a raise from the work's own escalation handler, so it does not
/// depend on how busy the Mac is; and it reads the priority of work it does not wait for
/// through a stream, which raises nothing.
struct OrderedTasksTests {
    @Test(.timeLimit(.minutes(1))) func piecesRunOneAfterAnotherInTheirOrder() async {
        let tasks = OrderedTasks(priority: .background)
        let done = Mutex<[Int]>([])
        for index in 0..<50 {
            tasks.add {
                // A piece that suspends does not let the next one begin.
                await Task.yield()
                done.withLock { $0.append(index) }
            }
        }
        await tasks.add {}.value
        #expect(done.withLock { $0 } == Array(0..<50))
    }

    @Test(.timeLimit(.minutes(1))) func awaitingAPieceRaisesThePiecesBeforeItAndNoneAfter() async {
        let tasks = OrderedTasks(priority: .background)
        let (raised, raise) = AsyncStream.makeStream(of: Void.self)
        let (gate, open) = AsyncStream.makeStream(of: Void.self)
        let (started, start) = AsyncStream.makeStream(of: Void.self)
        let (later, laterPriority) = AsyncStream.makeStream(of: TaskPriority.self)
        let first = tasks.add { () -> TaskPriority in
            await withTaskPriorityEscalationHandler {
                start.yield()
                for await _ in gate { break }
            } onPriorityEscalated: { _, _ in
                raise.yield()
            }
            return Task.currentPriority
        }
        let second = tasks.add { Task.currentPriority }
        tasks.add { laterPriority.yield(Task.currentPriority) }

        // A raise before the work's handler is in place would not be heard.
        for await _ in started { break }
        let waiter = Task(priority: .userInitiated) { await second.value }
        // The first piece hears of the raise while the second's waiter waits for it.
        for await _ in raised { break }
        open.yield()
        #expect(await waiter.value >= .userInitiated)
        #expect(await first.value >= .userInitiated)
        // The piece after the one waited for keeps its own priority.
        var iterator = later.makeAsyncIterator()
        #expect(await iterator.next() == .background)
    }

    /// A task that takes too long is raised, and with it the work it waits for.
    @Test(.timeLimit(.minutes(1))) func aLateTaskRaisesTheWorkItWaitsFor() async throws {
        let clock = TestClock()
        let raised = Mutex<TaskPriority?>(nil)
        let (starts, start) = AsyncStream.makeStream(of: Void.self)
        let work = Task(priority: .background) {
            start.yield()
            while Task.currentPriority == .background { try? await Task.sleep(for: .milliseconds(1)) }
            raised.withLock { $0 = Task.currentPriority }
        }
        for await _ in starts { break }
        Task(priority: .background) { await work.value }.raiseWhenLate(on: clock)
        await clock.advance(by: Lateness.patience)
        while raised.withLock({ $0 }) == nil { try await Task.sleep(for: .milliseconds(1)) }
        #expect(raised.withLock { $0 } == .utility)
    }
}
