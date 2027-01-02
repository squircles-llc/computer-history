import Foundation
import Synchronization
import Testing
@testable import App

@Suite(.temporaryFolder, .timeLimit(.minutes(1)))
struct SemanticIndexTests {
    private let start = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func makeLibrary() async throws -> Library {
        let location = LibraryLocation(directory: TemporaryFolder.current)
        let library = try Library(location: location, device: DeviceIdentity(identifier: "test-device", model: "Test"), commitInterval: nil)
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        try await library.sealChunk(id: 1, frameCount: 100, byteCount: 0)
        return library
    }

    private func record(_ id: Int64, in library: Library, replacing: Bool = false, text: String) async throws {
        if !replacing {
            let date = start.addingTimeInterval(Double(id))
            try await library.insert(FrameRecord(id: id, date: date, chunkID: 1, chunkIndex: Int(id - 1), windowSpanID: nil))
        }
        try await library.setReading(TextReading(source: .recognition, passages: [.init(part: .frontWindow, text: text)]), forFrame: id)
    }

    private func store(_ library: Library) throws -> VectorStore {
        try VectorStore(directory: library.location.entryVectorsDirectory.appending(path: "test"), format: .signedBytes, dimension: 64)
    }

    private func check(_ index: SemanticIndex, done: Int, total: Int) async throws {
        let stage = try await index.stage()
        #expect(stage == .counted(.init(done: done, total: total)))
        let empty = IndexingProgress.Count(done: 0, total: 0)
        let progress = IndexingProgress(text: empty, speech: .checking, words: empty, meaning: stage, pictures: .checking)
        let remaining: SearchReadiness.Work = total == done ? .upToDate : .left(total - done, .passages)
        #expect(SearchReadiness(progress).work[.meaning] == remaining)
    }

    /// Replacing a frame can remove an entry on every pass. Older work can
    /// remain deferred throughout without holding up the new entries.
    @Test(arguments: [false, true])
    func repeatedReplacementsKeepNewEntriesEligible(deferOlderWork: Bool) async throws {
        let library = try await makeLibrary()
        try await record(1, in: library, text: "older")
        try await record(2, in: library, text: "initial")
        let calls = Mutex<[String]>([])
        let index = SemanticIndex(library: library, store: try store(library)) { text, _ in
            calls.withLock { $0.append(text) }
            return [[Float](repeating: 0.125, count: 64)]
        }
        await index.indexRecent()
        try await check(index, done: 0, total: 2)
        for round in 1...3 {
            try await record(2, in: library, replacing: true, text: "corrected \(round)")
            try await record(Int64(round + 2), in: library, text: "capture \(round)")
            try await library.commit()
            #expect(try await library.entryMarks().removalCount == round)
            if deferOlderWork { #expect(!(await index.indexWaiting(shouldDefer: { true }))) }
            await index.indexRecent()
            try await check(index, done: round + 1, total: round + 2)
            await index.indexRecent()
            #expect(calls.withLock { $0 } == (1...round).flatMap { ["capture \($0)", "corrected \($0)"] })
        }
        #expect(await index.indexWaiting(shouldDefer: { false }))
        #expect(calls.withLock { $0.last } == "older")
        try await check(index, done: 5, total: 5)
        let live = try await library.entryIdentifiers(after: 0, upTo: .max, limit: .max)
        #expect(try store(library).storedIdentifiers == Set(live))
        try await library.close()
    }

    @Test func removalWithPendingNewEntriesKeepsTheOlderQueueSeparate() async throws {
        let library = try await makeLibrary()
        try await record(1, in: library, text: "first")
        try await record(2, in: library, text: "second")
        let index = SemanticIndex(library: library, store: try store(library)) { _, _ in
            [[Float](repeating: 0.125, count: 64)]
        }
        await index.indexRecent()
        try await record(3, in: library, text: "fresh")
        try await library.setNoText(forFrame: 1)
        try await library.commit()
        try await index.finishRemovalIfNeeded()
        await index.indexRecent()
        try await check(index, done: 1, total: 2)
        let restarted = SemanticIndex(library: library, store: try store(library)) { _, _ in
            [[Float](repeating: 0.125, count: 64)]
        }
        await restarted.indexRecent()
        try await check(restarted, done: 1, total: 2)
        #expect(await restarted.indexWaiting(shouldDefer: { false }))
        try await check(restarted, done: 2, total: 2)
        try await library.close()
    }

    /// A deletion ends the batch in work at its next entry: its result would be dropped.
    @Test func aDeletionEndsTheBatchInWork() async throws {
        let library = try await makeLibrary()
        for id in 1...20 { try await record(Int64(id), in: library, text: "entry \(id)") }
        let gate = TestSuspension()
        defer { gate.release() }
        let count = Mutex(0)
        let index = SemanticIndex(library: library, store: try store(library)) { _, _ in
            count.withLock { $0 += 1 }
            await gate.suspendOnce()
            return [[Float](repeating: 0.125, count: 64)]
        }
        await index.indexRecent()
        let waiting = Task { await index.indexWaiting(shouldDefer: { false }) }
        try await gate.waitForArrival(during: waiting)
        try await index.reset()
        gate.release()
        #expect(!(await waiting.value))
        #expect(count.withLock { $0 } == 1)
        #expect(await index.indexWaiting(shouldDefer: { false }))
        try await check(index, done: 20, total: 20)
        try await library.close()
    }

    /// The entries finished before a failure are stored, and only the others are made again.
    @Test func aFailureKeepsTheEntriesFinishedBeforeIt() async throws {
        struct Failure: Error {}
        let library = try await makeLibrary()
        for id in 1...5 { try await record(Int64(id), in: library, text: "entry \(id)") }
        let calls = Mutex<[String]>([])
        let index = SemanticIndex(library: library, store: try store(library)) { text, _ in
            let count = calls.withLock { $0.append(text); return $0.count }
            if count == 3 { throw Failure() }
            return [[Float](repeating: 0.125, count: 64)]
        }
        await index.indexRecent()
        #expect(!(await index.indexWaiting(shouldDefer: { false })))
        try await check(index, done: 2, total: 5)
        #expect(await index.indexWaiting(shouldDefer: { false }))
        try await check(index, done: 5, total: 5)
        #expect(calls.withLock { $0 } == ["entry 5", "entry 4", "entry 3", "entry 3", "entry 2", "entry 1"])
        try await library.close()
    }

    /// New text goes before the entries that wait, whichever batch began first.
    @Test(arguments: [false, true]) func newTextGoesBeforeWaitingEntries(waitingBeginsFirst: Bool) async {
        let turns = BatchTurns()
        let early = turns.begin(goesFirst: !waitingBeginsFirst)
        let late = turns.begin(goesFirst: waitingBeginsFirst)
        let (waiting, new) = waitingBeginsFirst ? (early, late) : (late, early)
        await turns.turn(of: new)
        let order = Mutex<[String]>([])
        let resumed = Task {
            await turns.turn(of: waiting)
            order.withLock { $0.append("waiting") }
        }
        for _ in 0..<100 { await Task.yield() }
        order.withLock { $0.append("new") }
        turns.end(new)
        await resumed.value
        #expect(order.withLock { $0 } == ["new", "waiting"])
        turns.end(waiting)
    }

    @Test func deletingAnEntryDuringEmbeddingDropsItsResult() async throws {
        let library = try await makeLibrary()
        try await record(1, in: library, text: "first")
        let gate = TestSuspension()
        defer { gate.release() }
        let index = SemanticIndex(library: library, store: try store(library)) { _, _ in
            await gate.suspendOnce()
            return [[Float](repeating: 0.125, count: 64)]
        }
        await index.indexRecent()
        let waiting = Task { await index.indexWaiting(shouldDefer: { false }) }
        try await gate.waitForArrival(during: waiting)
        try await record(1, in: library, replacing: true, text: "second")
        try await library.commit()
        gate.release()
        _ = await waiting.value
        #expect(try store(library).count == 0)
        try await check(index, done: 0, total: 1)
        await index.indexRecent()
        try await check(index, done: 1, total: 1)
        try await library.close()
    }

    @Test func aPendingRemovalIsCountedBeforeTheNextPass() async throws {
        let library = try await makeLibrary()
        try await record(1, in: library, text: "waiting")
        let index = SemanticIndex(library: library, store: try store(library)) { _, _ in
            [[Float](repeating: 0.125, count: 64)]
        }
        await index.indexRecent()
        try await record(2, in: library, text: "available")
        await index.indexRecent()
        try await check(index, done: 1, total: 2)
        try await library.setNoText(forFrame: 1)
        try await library.commit()
        try await check(index, done: 1, total: 1)
        try await library.close()
    }

    /// A comparison can retire a pending entry between reading a batch and
    /// publishing it. The last of the 33 eligible entries still belongs to this pass.
    @Test(arguments: [false, true])
    func aRetiredEntryDoesNotEndThePass(recentFirst: Bool) async throws {
        let library = try await makeLibrary()
        let gate = TestSuspension()
        defer { gate.release() }
        let calls = Mutex<[String]>([])
        let index = SemanticIndex(library: library, store: try store(library)) { text, _ in
            calls.withLock { $0.append(text) }
            await gate.suspendOnce()
            return [[Float](repeating: 0.125, count: 64)]
        }
        if recentFirst {
            try await record(1, in: library, text: "older")
            await index.indexRecent()
        }
        let first: Int64 = recentFirst ? 2 : 1
        let last = first + 32
        for id in first...last { try await record(id, in: library, text: "entry \(id)") }
        if !recentFirst { await index.indexRecent() }

        let pass = Task {
            if recentFirst {
                await index.indexRecent()
                return true
            }
            return await index.indexWaiting(shouldDefer: { false })
        }
        try await gate.waitForArrival(during: pass)
        try await library.setNoText(forFrame: last)
        if recentFirst { try await record(last + 1, in: library, text: "later") }
        try await library.commit()
        if recentFirst {
            // An expired grant still compares the entries before deferring.
            #expect(!(await index.indexWaiting(shouldDefer: { true })))
        } else {
            await index.indexRecent()
        }
        gate.release()
        #expect(await pass.value)
        let expected = (first...last).reversed().map { "entry \($0)" }
        #expect(calls.withLock { $0 } == expected)
        try await check(index, done: 32, total: recentFirst ? 34 : 32)
        await index.indexRecent()
        #expect(await index.indexWaiting(shouldDefer: { false }))
        #expect(calls.withLock { $0 } == expected + (recentFirst ? ["later", "older"] : []))
        let live = try await library.entryIdentifiers(after: 0, upTo: .max, limit: .max)
        #expect(try store(library).storedIdentifiers == Set(live))
        try await check(index, done: live.count, total: live.count)
        try await library.close()
    }

    /// A request to defer applies between entries. Canceling the task
    /// discards the whole unpublished batch, including a late result.
    @Test(arguments: [false, true])
    func interruptedOlderWorkResumesAtTheFirstUnpublishedEntry(cancel: Bool) async throws {
        let library = try await makeLibrary()
        for id in 1...3 { try await record(Int64(id), in: library, text: "entry \(id)") }
        let gate = TestSuspension()
        defer { gate.release() }
        let calls = Mutex<[String]>([])
        let index = SemanticIndex(library: library, store: try store(library)) { text, _ in
            calls.withLock { $0.append(text) }
            if text == "entry 2" { await gate.suspendOnce() }
            return [[Float](repeating: 0.125, count: 64)]
        }
        await index.indexRecent()
        let stop = Mutex(false)
        let pass = Task {
            await index.indexWaiting {
                stop.withLock { pending in
                    defer { pending = false }
                    return pending
                }
            }
        }
        try await gate.waitForArrival(during: pass)
        if cancel { pass.cancel() } else { stop.withLock { $0 = true } }
        gate.release()
        #expect(!(await pass.value))
        let started = ["entry 3", "entry 2"]
        #expect(calls.withLock { $0 } == started)
        try await check(index, done: cancel ? 0 : 2, total: 3)
        #expect(await index.indexWaiting(shouldDefer: { false }))
        #expect(calls.withLock { $0 } == (cancel ? started : []) + started + ["entry 1"])
        #expect(try store(library).count == 3)
        try await check(index, done: 3, total: 3)
        try await library.close()
    }

    /// A change of model lets go of the model for queries it replaces and holds the new one
    /// while search is open, and a let-go that comes after still wins: each hold is let go
    /// once. (The change does not wait for either: it runs between deletions. A load that
    /// hangs could not be made here: a pipe in place of the tokenizer is read at once.)
    @Test func aChangeOfModelMovesTheHoldOfTheModelForQueries() async throws {
        let library = try await makeLibrary()
        let index = SemanticIndex(library: library)
        let provenance = Provenance(identifier: "test", digest: String(repeating: "0", count: 64), processingVersion: TextEmbedder.processingVersion)
        // No files: each load fails at once, and the holds count all the same.
        let first = TemporaryFolder.current.appending(path: "first-\(UUID().uuidString)")
        let second = TemporaryFolder.current.appending(path: "second-\(UUID().uuidString)")

        await index.setModel(.standard, installed: (first, provenance))
        await index.holdModelForQueries()
        let replaced = try #require(await index.queryEmbedder)
        #expect(await replaced.isHeld)

        await index.setModel(.standard, installed: (second, provenance))
        let current = try #require(await index.queryEmbedder)
        #expect(current !== replaced)
        // The hold moves in its own time after the change.
        for _ in 0..<300 {
            let replacedIsHeld = await replaced.isHeld, currentIsHeld = await current.isHeld
            if !replacedIsHeld && currentIsHeld { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await !replaced.isHeld)
        #expect(await current.isHeld)

        // Search closes; then the model is removed while it is closed.
        await index.letGoOfModelForQueries()
        #expect(await !current.isHeld)
        await index.setModel(.standard, installed: nil)
        try await Task.sleep(for: .milliseconds(100))
        #expect(await !current.isHeld)
        #expect(await !replaced.isHeld)
    }
}
