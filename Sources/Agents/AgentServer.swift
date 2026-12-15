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
        state.withLock { state in
            // A stop can race with accept. Publish only a started connection,
            // and only if this listener is still serving requests.
            guard state.listener?.descriptor == listener else {
                Darwin.close(descriptor)
                return
            }
            connection.start { [weak self] in
                _ = self?.state.withLock { $0.connections.removeValue(forKey: key) }
            }
            state.connections[key] = connection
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
        var requests = PendingRequests()
        var batches: [UUID: Batch] = [:]
    }

    /// The requests being answered. A request is known by a lifetime of its own, not by the
    /// identifier the agent gave it: an agent that uses an identifier again while the first
    /// request is still answered has two requests under it, and the end of one must not
    /// take the other out of reach of a cancellation or of the connection's close.
    struct PendingRequests {
        private var tasks: [UUID: (key: String, task: Task<Void, Never>)] = [:]

        var isEmpty: Bool { tasks.isEmpty }

        mutating func add(_ task: Task<Void, Never>, lifetime: UUID, key: String) {
            tasks[lifetime] = (key, task)
        }

        /// A cancellation names only the agent's identifier, so it reaches every request under it.
        func tasks(under key: String) -> [Task<Void, Never>] {
            tasks.values.filter { $0.key == key }.map(\.task)
        }

        mutating func remove(_ lifetime: UUID) {
            tasks[lifetime] = nil
        }

        mutating func removeAll() -> [Task<Void, Never>] {
            defer { tasks.removeAll() }
            return tasks.values.map(\.task)
        }
    }

    /// A batch whose answers are being gathered.
    struct Batch {
        private var left: Int
        private var answers: [AgentProtocol.Reply] = []

        init(left: Int) { self.left = left }

        /// A notification or a cancelled request counts toward completion
        /// without taking a place in the answer.
        mutating func finish(_ answer: AgentProtocol.Reply?) -> [AgentProtocol.Reply]? {
            if let answer { answers.append(answer) }
            left -= 1
            return left == 0 ? answers : nil
        }
    }

    init(descriptor: Int32, protocolHandler: AgentProtocol) {
        self.descriptor = descriptor
        self.protocolHandler = protocolHandler
    }

    func start(onClose: @escaping @Sendable () -> Void) {
        let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setEventHandler { [self] in read() }
        // The descriptor cannot be reused until Dispatch has finished with it.
        source.setCancelHandler { [descriptor] in
            Darwin.close(descriptor)
            onClose()
        }
        state.withLock { $0.source = source }
        source.resume()
    }

    /// Ends the connection now: answers still in work are dropped.
    func end() {
        // A slow reader can have the queue waiting for room. Wake it while the
        // descriptor still belongs to this connection. Only the queue closes it.
        state.withLock {
            if !$0.isClosed { _ = shutdown(descriptor, SHUT_RDWR) }
        }
        queue.async { [self] in close() }
    }

    private func read() {
        var bytes = [UInt8](repeating: 0, count: 65536)
        let count = Darwin.read(descriptor, &bytes, bytes.count)
        guard count > 0 else {
            if count < 0, errno == EINTR || errno == EAGAIN { return }
            // Stop reading after EOF, but keep the descriptor for outstanding
            // answers. Closing the connection balances this suspension.
            state.withLock {
                guard !$0.inputEnded else { return }
                $0.inputEnded = true
                $0.source?.suspend()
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
        let revision = protocolHandler.tools.revision
        let received = protocolHandler.read(line, in: session)
        let batch = received.isBatch ? UUID() : nil
        if let batch {
            guard !received.elements.isEmpty else { return }
            state.withLock { $0.batches[batch] = Batch(left: received.elements.count) }
        }
        for element in received.elements {
            guard !state.withLock({ $0.isClosed }) else { return }
            switch element {
            case .answer(let answer):
                deliver(.fixed(answer), batch: batch)
            case .message(let message) where message.method == AgentProtocol.cancelledMethod:
                // A cancelled request is not answered (the protocol's rule for cancellation).
                if let identifier = message.params?["requestId"] {
                    for request in state.withLock({ $0.requests.tasks(under: Self.key(of: identifier)) }) { request.cancel() }
                }
                deliver(nil, batch: batch)
            case .message(let message):
                let key = message.id.map(Self.key) ?? UUID().uuidString
                // An agent waits for each answer, and no quality of service comes with it over
                // the socket; without one the task would take the priority of whatever thread
                // read the line.
                let lifetime = UUID()
                let task = Task(priority: .userInitiated) { [self] in
                    let reply = await protocolHandler.reply(to: message, in: session, revision: revision)
                    let isCancelled = Task.isCancelled
                    queue.async { [self] in
                        deliver(isCancelled ? nil : reply, batch: batch)
                        state.withLock { $0.requests.remove(lifetime) }
                        closeWhenAnswered()
                    }
                }
                state.withLock { $0.requests.add(task, lifetime: lifetime, key: key) }
            }
        }
    }

    /// Writes an answer on a line of its own, or keeps it for its batch until the batch's
    /// last element is done, when the batch's answers are written as one array. `nil` is
    /// an element done without an answer.
    private func deliver(_ answer: AgentProtocol.Reply?, batch: UUID?) {
        guard let batch else {
            if let answer { write([answer], asBatch: false) }
            return
        }
        let answers = state.withLock { state -> [AgentProtocol.Reply]? in
            let answers = state.batches[batch]?.finish(answer)
            if answers != nil { state.batches[batch] = nil }
            return answers
        }
        // A batch of notifications alone is not answered.
        guard let answers, !answers.isEmpty else { return }
        write(answers, asBatch: true)
    }

    private func write(_ replies: [AgentProtocol.Reply], asBatch: Bool) {
        guard !state.withLock({ $0.isClosed }) else { return }
        let complete = Self.write(replies, asBatch: asBatch, using: protocolHandler, send: { bytes in
            UnixSocket.send(bytes, to: descriptor)
        }, wait: {
            UnixSocket.waitToWrite(descriptor)
        })
        if !complete { close() }
    }

    /// A batch can wait for another task, and even a single reply can wait for
    /// room on the socket. Recheck at each transfer, without holding up Settings.
    /// The send closure runs under the locks of the revision. It must not wait or read
    /// the revision. No complete batch can follow a truncated line.
    static func write(
        _ replies: [AgentProtocol.Reply], asBatch: Bool, using handler: AgentProtocol,
        send: (UnsafeRawBufferPointer) -> UnixSocket.Transfer, wait: () -> Bool
    ) -> Bool {
        while true {
            var line = Data()
            // The answers that the line holds, each with what it was made at.
            var held: [AgentTools.Revision] = []
            if asBatch { line.append(UInt8(ascii: "[")) }
            for (index, reply) in replies.enumerated() {
                if index > 0 { line.append(UInt8(ascii: ",")) }
                var holds = true
                if case .tool(_, let original, _, _) = reply {
                    holds = handler.tools.holds(original)
                    if holds { held.append(original) }
                }
                line.append(handler.encoded(reply, holds: holds))
            }
            let needsCheck = !held.isEmpty
            if asBatch { line.append(UInt8(ascii: "]")) }
            line.append(UInt8(ascii: "\n"))
            let complete = line.withUnsafeBytes { (buffer: UnsafeRawBufferPointer) -> Bool? in
                var offset = 0
                while offset < buffer.count {
                    let part = UnsafeRawBufferPointer(rebasing: buffer[offset...])
                    let transfer = needsCheck ? handler.tools.ifCurrent(held) { send(part) } : send(part)
                    switch transfer {
                    case .sent(let count):
                        guard count > 0 else { return false }
                        offset += count
                    case .interrupted:
                        continue
                    case .blocked:
                        guard wait() else { return false }
                    case .failed:
                        return false
                    case nil:
                        // Before the first byte, rebuild the line with refusals. Once a
                        // line has begun, close without sending any more of its data.
                        return offset == 0 ? nil : false
                    }
                }
                return true
            }
            if let complete { return complete }
        }
    }

    private static func key(of identifier: JSONValue) -> String {
        String(decoding: identifier.encoded(), as: UTF8.self)
    }

    private func closeWhenAnswered() {
        let isDone = state.withLock { $0.inputEnded && $0.requests.isEmpty }
        if isDone { close() }
    }

    private func close() {
        let requests = state.withLock { state -> [Task<Void, Never>] in
            guard !state.isClosed else { return [] }
            state.isClosed = true
            state.source?.cancel()
            if state.inputEnded { state.source?.resume() }
            state.source = nil
            state.batches.removeAll()
            return state.requests.removeAll()
        }
        for request in requests { request.cancel() }
    }
}
