import Foundation

/// Does work for requests that come faster than the work can be done, the latest first: a
/// request made while the work runs waits in place of any other waiting, and is done next.
/// Work that was started is finished, so that something is shown while requests keep
/// coming; abandoning it for each newer request would show nothing until they stop.
@MainActor final class LatestRequests<Request> {
    private let work: (Request) async -> Void
    private var waiting: Request?
    private var isWorking = false

    init(work: @escaping (Request) async -> Void) {
        self.work = work
    }

    func request(_ request: Request) {
        waiting = request
        guard !isWorking else { return }
        isWorking = true
        Task {
            while let request = waiting {
                waiting = nil
                await work(request)
            }
            isWorking = false
        }
    }

    /// Drops the request that waits, if any; work that was started is finished.
    func dropWaiting() {
        waiting = nil
    }
}
