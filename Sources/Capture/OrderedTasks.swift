import Synchronization

/// Work done one piece after another, in the order it was given, each piece a task of its
/// own that begins once the piece before it has ended.
///
/// So pieces never interleave, also when a piece is an actor's method that awaits: an actor
/// runs another call while one awaits, and a piece here does not begin before the one
/// before it has returned.
///
/// Each piece awaits the task of the piece before it, and whoever needs a piece done awaits
/// its task (`add` returns it). Swift raises a task while a task of higher priority awaits
/// it, and with it the tasks that one awaits, and the actors and threads they run on. So a
/// wait by more important work raises the piece it waits for and every piece before it, for
/// as long as they take, and the pieces given after it keep their own priority. A
/// continuation resumed by the work would raise nothing: the work would run at its own
/// priority while the waiter waits.
nonisolated final class OrderedTasks: Sendable {
    private let priority: TaskPriority
    /// Awaits the piece given last.
    private let last = Mutex<(@Sendable () async -> Void)?>(nil)

    /// - Parameter priority: The priority of a piece while nothing of higher priority waits for it.
    init(priority: TaskPriority) {
        self.priority = priority
    }

    /// Has `work` done after every piece given before it, at `priority` when that is given: the
    /// pieces before it are then raised to it. Callable from any thread; never
    /// blocks. Await the task's value to wait for the piece, which lends it the priority of
    /// the waiting task.
    @discardableResult
    func add<Value: Sendable>(priority: TaskPriority? = nil, _ work: @escaping @Sendable () async -> Value) -> Task<Value, Never> {
        last.withLock { last in
            let previous = last
            let task = Task(priority: priority ?? self.priority) {
                await previous?()
                return await work()
            }
            last = { _ = await task.value }
            return task
        }
    }
}
