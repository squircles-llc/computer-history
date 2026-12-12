import Foundation
import Network
import Synchronization

/// A small HTTP server on this Mac for tests of downloading. It serves the files it is
/// given, with the headers given for each, honours a request for the rest of a file, and can
/// be told to misbehave. A request with a query is served the file at its path when no file
/// was given for the path with that query.
nonisolated final class TestHTTPServer: Sendable {
    /// What the server does with one request in place of serving the file.
    enum Fault: Sendable {
        /// Answers with a status and headers, and no file.
        case status(Int, headers: [String: String] = [:])
        /// Promises the whole answer, sends this many bytes of it and then nothing, until
        /// `cutConnections` closes the connection.
        case stallAfter(Int)
        /// Sends the whole file whatever part was asked for.
        case ignoreRange
    }

    struct Request: Sendable, Equatable {
        let path: String
        /// The first byte asked for, when the request asked for the rest of a file.
        let rangeStart: Int?
    }

    private struct State {
        var files: [String: Data] = [:]
        var headers: [String: [String: String]] = [:]
        var faults: [String: [Fault]] = [:]
        var requests: [Request] = []
        var connections: [NWConnection] = []
        var answersNothing = false
    }

    private let state = Mutex(State())
    private let listener: NWListener
    private let queue = DispatchQueue(label: "TestHTTPServer")
    let port: UInt16

    var baseURL: URL { URL(string: "http://127.0.0.1:\(port)/")! }
    var requests: [Request] { state.withLock { $0.requests } }

    init() async throws {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        self.listener = listener
        let ready = AsyncStream<Bool>.makeStream()
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.continuation.yield(true)
            case .failed, .cancelled: ready.continuation.yield(false)
            default: break
            }
        }
        // The handler needs `self`, which does not exist yet; it is set below.
        let pending = Mutex<[NWConnection]>([])
        listener.newConnectionHandler = { connection in pending.withLock { $0.append(connection) } }
        listener.start(queue: queue)
        var iterator = ready.stream.makeAsyncIterator()
        guard await iterator.next() == true, let port = listener.port?.rawValue else { throw URLError(.cannotConnectToHost) }
        self.port = port
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        for connection in pending.withLock({ $0 }) { serve(connection) }
    }

    func setFile(_ data: Data?, at path: String, headers: [String: String] = [:]) {
        state.withLock {
            $0.files[path] = data
            $0.headers[path] = headers
        }
    }

    /// Has the next requests for `path` meet these faults, one each, before the file is served.
    func addFaults(_ faults: [Fault], at path: String) {
        state.withLock { $0.faults[path, default: []] += faults }
    }

    func stop() {
        listener.cancel()
        cutConnections()
    }

    /// From now on closes every connection without an answer, as a source that is down does,
    /// and keeps its port. A stopped server's port is free for any other server to take, and
    /// then answers for it.
    func stopAnswering() {
        state.withLock { $0.answersNothing = true }
        cutConnections()
    }

    /// Closes every connection the server has open.
    func cutConnections() {
        for connection in state.withLock({ $0.connections }) { connection.cancel() }
    }

    private func serve(_ connection: NWConnection) {
        let answers = state.withLock { state in
            if !state.answersNothing { state.connections.append(connection) }
            return !state.answersNothing
        }
        guard answers else { return connection.cancel() }
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                self.respond(to: String(decoding: buffer[..<end.lowerBound], as: UTF8.self), on: connection)
            } else if isComplete || error != nil {
                connection.cancel()
            } else {
                self.receive(on: connection, buffer: buffer)
            }
        }
    }

    private func respond(to head: String, on connection: NWConnection) {
        let lines = head.components(separatedBy: "\r\n")
        let path = String((lines.first?.split(separator: " ").dropFirst().first ?? "/").dropFirst())
        var rangeStart: Int?
        for line in lines.dropFirst() where line.lowercased().hasPrefix("range:") {
            let value = line.dropFirst("range:".count).trimmingCharacters(in: .whitespaces)
            rangeStart = Int(value.dropFirst("bytes=".count).split(separator: "-").first ?? "")
        }
        let (file, fileHeaders, fault): (Data?, [String: String], Fault?) = state.withLock { state in
            state.requests.append(Request(path: path, rangeStart: rangeStart))
            let fault = state.faults[path]?.first
            if fault != nil { state.faults[path]?.removeFirst() }
            let served = state.files[path] != nil ? path : String(path.prefix { $0 != "?" })
            return (state.files[served], state.headers[served] ?? [:], fault)
        }

        func send(status: String, headers: [String: String], body: Data, sentByteCount: Int? = nil) {
            var head = "HTTP/1.1 \(status)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n"
            for (name, value) in headers { head += "\(name): \(value)\r\n" }
            head += "\r\n"
            let data = Data(head.utf8) + body.prefix(sentByteCount ?? body.count)
            connection.send(content: data, completion: .contentProcessed { _ in
                if sentByteCount == nil { connection.cancel() }
            })
        }

        if case .status(let status, let headers) = fault {
            return send(status: "\(status) Fault", headers: headers, body: Data())
        }
        guard let file else { return send(status: "404 Not Found", headers: [:], body: Data()) }
        var body = file
        var status = "200 OK"
        var headers = fileHeaders
        if let rangeStart, !isIgnoringRange(fault) {
            guard rangeStart < file.count else {
                return send(status: "416 Range Not Satisfiable", headers: ["Content-Range": "bytes */\(file.count)"], body: Data())
            }
            body = file.suffix(from: file.startIndex + rangeStart)
            status = "206 Partial Content"
            headers["Content-Range"] = "bytes \(rangeStart)-\(file.count - 1)/\(file.count)"
        }
        switch fault {
        case .stallAfter(let count): send(status: status, headers: headers, body: body, sentByteCount: count)
        default: send(status: status, headers: headers, body: body)
        }
    }

    private func isIgnoringRange(_ fault: Fault?) -> Bool {
        if case .ignoreRange = fault { true } else { false }
    }
}
