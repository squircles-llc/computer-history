import Foundation
import Synchronization

/// One request for a file, or for the rest of it, written to disk as it arrives.
///
/// The bytes are appended to the file at `destination`. When the server gives the whole
/// file although the rest was asked for, the file is started over.
nonisolated final class ModelFileTransfer: NSObject, URLSessionDataDelegate, Sendable {
    enum Outcome: Sendable {
        /// The server sent all it had to send.
        case complete
        /// The server answered with a status that is not the file.
        case refused(status: Int, retryAfter: Duration?)
        /// The server sent another part of the file than the one asked for.
        case misplaced
        /// The connection failed or the request was cancelled.
        case failed(any Error)
        /// The file could not be written.
        case unwritable(any Error)
    }

    private struct State {
        var handle: FileHandle?
        var outcome: Outcome?
        var continuation: CheckedContinuation<Outcome, Never>?
        var task: URLSessionDataTask?
        var position: Int64 = 0
    }

    private let state = Mutex(State())
    private let destination: URL
    private let offset: Int64
    private let onPosition: @Sendable (Int64) -> Void
    private let onWaiting: @Sendable (Bool) -> Void
    private let isNetworkAvailable: @Sendable () async -> Bool

    /// - Parameters:
    ///   - offset: How many bytes of the file `destination` already holds.
    ///   - onPosition: Told how many bytes of the file are on disk, as they arrive.
    ///   - onWaiting: Told when the request waits for a network connection, and when it stops waiting.
    ///   - isNetworkAvailable: Whether this Mac has a network connection at all.
    init(
        destination: URL, offset: Int64, onPosition: @escaping @Sendable (Int64) -> Void, onWaiting: @escaping @Sendable (Bool) -> Void,
        isNetworkAvailable: @escaping @Sendable () async -> Bool
    ) {
        self.destination = destination
        self.offset = offset
        self.onPosition = onPosition
        self.onWaiting = onWaiting
        self.isNetworkAvailable = isNetworkAvailable
    }

    func run(from url: URL, configuration: URLSessionConfiguration) async -> Outcome {
        var request = URLRequest(url: url)
        // A compressed body could not be continued by byte position.
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if offset > 0 { request.setValue("bytes=\(offset)-", forHTTPHeaderField: "Range") }
        let session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let task = session.dataTask(with: request)
                state.withLock {
                    $0.continuation = continuation
                    $0.task = task
                }
                task.resume()
                if Task.isCancelled { task.cancel() }
            }
        } onCancel: {
            state.withLock { $0.task }?.cancel()
        }
    }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        onWaiting(false)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        let decision: Outcome? = state.withLock { state in
            do {
                switch status {
                case 206:
                    guard Self.firstByte(ofRange: (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Range")) == offset else {
                        return .misplaced
                    }
                    let handle = try FileHandle(forWritingTo: destination)
                    try handle.seekToEnd()
                    state.handle = handle
                    state.position = offset
                case 200:
                    // The whole file, whatever was asked for.
                    FileManager.default.createFile(atPath: destination.path, contents: nil)
                    state.handle = try FileHandle(forWritingTo: destination)
                    state.position = 0
                default:
                    return .refused(status: status, retryAfter: Self.delay(ofRetryAfter: (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After")))
                }
                return nil
            } catch {
                return .unwritable(error)
            }
        }
        if let decision {
            state.withLock { $0.outcome = decision }
            completionHandler(.cancel)
        } else {
            onPosition(state.withLock { $0.position })
            completionHandler(.allow)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let position: Int64? = state.withLock { state in
            guard state.outcome == nil, let handle = state.handle else { return nil }
            do {
                try handle.write(contentsOf: data)
                state.position += Int64(data.count)
                return state.position
            } catch {
                state.outcome = .unwritable(error)
                return nil
            }
        }
        if let position { onPosition(position) } else { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, taskIsWaitingForConnectivity task: URLSessionTask) {
        // The session waits when it cannot connect, whether the Mac has no network or the
        // server does not answer. Only the first is waited out here; the second is a failure.
        Task {
            if await isNetworkAvailable() {
                let isFirst = state.withLock { state in
                    guard state.outcome == nil else { return false }
                    state.outcome = .failed(URLError(.cannotConnectToHost))
                    return true
                }
                if isFirst { task.cancel() }
            } else if state.withLock({ $0.outcome == nil && $0.continuation != nil }) {
                onWaiting(true)
            }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        onWaiting(false)
        let (continuation, outcome): (CheckedContinuation<Outcome, Never>?, Outcome) = state.withLock { state in
            try? state.handle?.close()
            state.handle = nil
            let outcome = state.outcome ?? error.map { .failed($0) } ?? .complete
            defer { state.continuation = nil }
            return (state.continuation, outcome)
        }
        continuation?.resume(returning: outcome)
    }

    /// The position of the first byte a `Content-Range` header names: 100 in "bytes 100-199/200".
    static func firstByte(ofRange header: String?) -> Int64? {
        guard let header, let range = header.split(separator: " ").last, let first = range.split(separator: "-").first else { return nil }
        return Int64(first)
    }

    /// How long a `Retry-After` header asks to wait: a number of seconds or a date.
    static func delay(ofRetryAfter header: String?, now: Date = Date()) -> Duration? {
        guard let header = header?.trimmingCharacters(in: .whitespaces), !header.isEmpty else { return nil }
        if let seconds = Double(header) { return .seconds(max(seconds, 0)) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: header).map { .seconds(max($0.timeIntervalSince(now), 0)) }
    }
}
