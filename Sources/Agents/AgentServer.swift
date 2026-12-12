import Darwin
import Foundation
import OSLog
import Synchronization

/// Answers agents on a Unix domain socket, while agents are allowed.
///
/// An agent starts the app's executable as its server (`AgentRelay`), which passes the
/// agent's messages to this socket and the answers back. Each connection is one agent's
/// server process. Messages are lines of JSON-RPC, as on standard input and output, and
/// each is answered by `AgentProtocol` as soon as its answer is ready; the messages of a
/// batch are answered together, when the last is ready.
nonisolated final class AgentServer: Sendable {
    private let path: String
    private let protocolHandler: AgentProtocol
    private let queue = DispatchQueue(label: "AgentServer")
    private let state = Mutex(State())
    private let logger = Logger(subsystem: "Agents", category: "AgentServer")

    private struct State: ~Copyable {
        var listener: (descriptor: Int32, source: any DispatchSourceRead)?
        var connections: [ObjectIdentifier: AgentConnection] = [:]
    }

    init(protocolHandler: AgentProtocol, path: String) {
        self.path = path
        self.protocolHandler = protocolHandler
    }

    /// The setting that allows agents, as Settings names it.
    static var allowTitle: String {
        String(localized: "Allow external agents to use \(LocalizedText.appName)", comment: "A switch in Settings that lets other apps' AI agents search and read what the app recorded. The placeholder for the app’s name is the name as translated for the Finder; where your language gives the name another form in this sentence, write that form instead of the placeholder.")
    }

    /// The command that starts the app's executable as an agent's server (`AgentRelay`).
    static func command(executable: URL? = Bundle.main.executableURL) -> String {
        "\"\(executable?.path ?? "")\" \(AgentRelay.argument)"
    }

    /// Where the running app of a bundle identifier listens: in this user's own folder of
    /// the system (`confstr(_CS_DARWIN_USER_DIR)`), which only the user can open, which the
    /// system does not empty, and whose path has the same short length for every user, as
    /// a socket's address needs. The library's folder is not short enough for every name.
    static func socketPath(bundleIdentifier: String? = Bundle.main.bundleIdentifier) -> String {
        guard let bundleIdentifier else {
            preconditionFailure("The agents' socket is named after the bundle identifier, and this process has none.")
        }
        let length = confstr(_CS_DARWIN_USER_DIR, nil, 0)
        var folder = [CChar](repeating: 0, count: max(length, 1))
        confstr(_CS_DARWIN_USER_DIR, &folder, folder.count)
        let directory = String(decoding: folder.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
        return (directory.isEmpty ? NSTemporaryDirectory() : directory) + bundleIdentifier + ".agents"
    }

    var isListening: Bool { state.withLock { $0.listener != nil } }

    /// Starts listening, when it is not already.
    func start() {
        guard !isListening else { return }
        let descriptor: Int32
        do {
            descriptor = try UnixSocket.listen(at: path)
        } catch {
            logger.error("Could not listen for agents: \(error.localizedDescription)")
            return
        }
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [weak self] in self?.accept(on: descriptor) }
        source.setCancelHandler { close(descriptor) }
        state.withLock { $0.listener = (descriptor, source) }
        source.resume()
    }

    /// Stops listening, ends every connection, and removes the socket's file.
    func stop() {
        let (listener, connections) = state.withLock { state in
            defer {
                state.listener = nil
                state.connections = [:]
            }
            return (state.listener, Array(state.connections.values))
        }
        guard let listener else { return }
        listener.source.cancel()
        unlink(path)
        for connection in connections { connection.end() }
    }

    private func accept(on listener: Int32) {
        let descriptor = Darwin.accept(listener, nil, nil)
        guard descriptor >= 0 else { return }
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let connection = AgentConnection(descriptor: descriptor, protocolHandler: protocolHandler)
        let key = ObjectIdentifier(connection)
        state.withLock { $0.connections[key] = connection }
        connection.start { [weak self] in
            _ = self?.state.withLock { $0.connections.removeValue(forKey: key) }
        }
    }
}

/// One agent's server process, connected to the socket.
nonisolated final class AgentConnection: Sendable {
    private let descriptor: Int32
    private let protocolHandler: AgentProtocol
    /// Reads, writes and the state below happen on this queue, one at a time.
    private let queue = DispatchQueue(label: "AgentConnection")
    private let state = Mutex(State())
    /// What earlier messages of this connection settled, for agents of protocol versions
    /// that open with a handshake.
    let session = AgentSession()

    /// The longest message read; a longer one ends the connection.
    private static let maximumMessageLength = 4 << 20

    private struct State: ~Copyable {
        var source: (any DispatchSourceRead)?
        var buffer = Data()
        var inputEnded = false
        var isClosed = false
        var requests: [String: Task<Void, Never>] = [:]
        var batches: [UUID: Batch] = [:]
        var onClose: (@Sendable () -> Void)?
    }

    /// A batch whose answers are being gathered.
    private struct Batch {
        var left: Int
        var answers: [Data] = []
    }

    init(descriptor: Int32, protocolHandler: AgentProtocol) {
        self.descriptor = descriptor
        self.protocolHandler = protocolHandler
    }

    func start(onClose: @escaping @Sendable () -> Void) {
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [self] in read() }
        state.withLock {
            $0.source = source
            $0.onClose = onClose
        }
        source.resume()
    }

    /// Ends the connection now: answers still in work are dropped.
    func end() {
        queue.async { [self] in
            let requests = state.withLock { state in
                state.inputEnded = true
                return Array(state.requests.values)
            }
            for request in requests { request.cancel() }
            close()
        }
    }

    private func read() {
        var bytes = [UInt8](repeating: 0, count: 65536)
        let count = Darwin.read(descriptor, &bytes, bytes.count)
        guard count > 0 else {
            if count < 0, errno == EINTR || errno == EAGAIN { return }
            // The agent closed its end: what it asked is still answered, then the connection ends.
            state.withLock {
                $0.inputEnded = true
                $0.source?.cancel()
                $0.source = nil
            }
            closeWhenAnswered()
            return
        }
        let lines = state.withLock { state -> [Data]? in
            state.buffer.append(contentsOf: bytes[0..<count])
            var lines: [Data] = []
            while let end = state.buffer.firstIndex(of: UInt8(ascii: "\n")) {
                lines.append(state.buffer[state.buffer.startIndex..<end])
                state.buffer.removeSubrange(state.buffer.startIndex...end)
            }
            return state.buffer.count > Self.maximumMessageLength ? nil : lines
        }
        guard let lines else {
            end()
            return
        }
        for line in lines where line.contains(where: { !Character(UnicodeScalar($0)).isWhitespace }) { receive(Data(line)) }
    }

    private func receive(_ line: Data) {
        let received = protocolHandler.read(line, in: session)
        let batch = received.isBatch ? UUID() : nil
        if let batch {
            guard !received.elements.isEmpty else { return }
            state.withLock { $0.batches[batch] = Batch(left: received.elements.count) }
        }
        for element in received.elements {
            switch element {
            case .answer(let answer):
                deliver(answer, batch: batch)
            case .message(let message) where message.method == AgentProtocol.cancelledMethod:
                // A cancelled request is not answered (the protocol's rule for cancellation).
                if let identifier = message.params?["requestId"] {
                    _ = state.withLock { $0.requests[Self.key(of: identifier)] }?.cancel()
                }
                deliver(nil, batch: batch)
            case .message(let message):
                let key = message.id.map(Self.key) ?? UUID().uuidString
                // An agent waits for each answer, and no quality of service comes with it over
                // the socket; without one the task would take the priority of whatever thread
                // read the line.
                let task = Task(priority: .userInitiated) { [self] in
                    let reply = await protocolHandler.reply(to: message, in: session)
                    let isCancelled = Task.isCancelled
                    queue.async { [self] in
                        deliver(isCancelled ? nil : reply, batch: batch)
                        _ = state.withLock { $0.requests.removeValue(forKey: key) }
                        closeWhenAnswered()
                    }
                }
                state.withLock { $0.requests[key] = task }
            }
        }
    }

    /// Writes an answer on a line of its own, or keeps it for its batch until the batch's
    /// last element is done, when the batch's answers are written as one array. `nil` is
    /// an element done without an answer.
    private func deliver(_ answer: Data?, batch: UUID?) {
        guard let batch else {
            if let answer { write(answer) }
            return
        }
        let answers = state.withLock { state -> [Data]? in
            guard var done = state.batches[batch] else { return nil }
            if let answer { done.answers.append(answer) }
            done.left -= 1
            state.batches[batch] = done.left > 0 ? done : nil
            return done.left > 0 ? nil : done.answers
        }
        // A batch of notifications alone is not answered.
        guard let answers, !answers.isEmpty else { return }
        write(Data("[".utf8) + Data(answers.joined(separator: Data(",".utf8))) + Data("]".utf8))
    }

    private func write(_ answer: Data) {
        guard !state.withLock({ $0.isClosed }) else { return }
        UnixSocket.write(answer + Data("\n".utf8), to: descriptor)
    }

    private static func key(of identifier: JSONValue) -> String {
        String(decoding: identifier.encoded(), as: UTF8.self)
    }

    private func closeWhenAnswered() {
        let isDone = state.withLock { $0.inputEnded && $0.requests.isEmpty }
        if isDone { close() }
    }

    private func close() {
        let onClose = state.withLock { state -> (@Sendable () -> Void)? in
            guard !state.isClosed else { return nil }
            state.isClosed = true
            state.source?.cancel()
            state.source = nil
            defer { state.onClose = nil }
            return state.onClose
        }
        guard let onClose else { return }
        Darwin.close(descriptor)
        onClose()
    }
}
