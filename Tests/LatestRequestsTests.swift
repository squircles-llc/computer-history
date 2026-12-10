import Testing
@testable import App

/// Requests that come faster than their work: the work started is finished, and of those
/// that came meanwhile only the latest is done.
@MainActor struct LatestRequestsTests {
    @Test(.timeLimit(.minutes(1))) func onlyTheLatestWaitingRequestIsDone() async {
        var done: [Int] = []
        var release: CheckedContinuation<Void, Never>?
        let requests = LatestRequests<Int> { value in
            done.append(value)
            if value == 1 { await withCheckedContinuation { release = $0 } }
        }
        requests.request(1)
        // Let the first request's work start and wait.
        while release == nil { await Task.yield() }
        for value in 2...10 { requests.request(value) }
        release?.resume()
        while done.count < 2 { await Task.yield() }
        for _ in 0..<20 { await Task.yield() }
        #expect(done == [1, 10])

        // A request dropped while it waits is not done.
        release = nil
        requests.request(1)
        while release == nil { await Task.yield() }
        requests.request(11)
        requests.dropWaiting()
        release?.resume()
        for _ in 0..<20 { await Task.yield() }
        #expect(done == [1, 10, 1])
    }

    /// `finished()` returns once the latest request's work is done, also when the latest
    /// came while earlier work ran.
    @Test(.timeLimit(.minutes(1))) func finishedWaitsForTheLatestRequest() async {
        var done: [Int] = []
        let requests = LatestRequests<Int> { value in
            for _ in 0..<5 { await Task.yield() }
            done.append(value)
        }
        await requests.finished()
        #expect(done.isEmpty)
        requests.request(1)
        requests.request(2)
        await requests.finished()
        #expect(done == [2])
        requests.request(3)
        await Task.yield()
        requests.request(4)
        await requests.finished()
        #expect(done.last == 4)
    }
}
