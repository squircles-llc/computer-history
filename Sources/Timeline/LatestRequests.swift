import Foundation

/// Does work for requests that come faster than the work can be done, the latest first: a
/// request made while the work runs waits in place of any other waiting, and is done next.
/// Work that was started is finished, so that something is shown while requests keep
/// coming; abandoning it for each newer request would show nothing until they stop.
@MainActor final class LatestRequests<Request> {
    private let work: (Request) async -> Void
    private var waiting: Request?
    /// Does the work while there is a request; `nil` while there is none.
    private var worker: Task<Void, Never>?

    init(work: @escaping (Request) async -> Void) {
        self.work = work
    }

    func request(_ request: Request) {
        waiting = request
        guard worker == nil else { return }
        worker = Task {
            while let request = waiting {
                waiting = nil
                await work(request)
            }
            worker = nil
        }
    }

    /// Returns once the work for the latest request is done, or once nothing is left
    /// after a request was dropped.
    func finished() async {
        while let worker { await worker.value }
    }

    /// Whether a request waits for the work that runs: the work for an older request can
    /// leave undone what the newer one will do over.
    var hasWaiting: Bool { waiting != nil }

    /// Drops the request that waits, if any; work that was started is finished.
    func dropWaiting() {
        waiting = nil
    }
}
