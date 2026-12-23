import Foundation
import Synchronization

/// One JSON-RPC request or notification from an agent.
nonisolated struct AgentMessage: Sendable {
    /// `nil` for a notification. Otherwise a string or a number, as the protocol allows.
    let id: JSONValue?
    let method: String
    /// An object, or `nil` when the message has none.
    let params: JSONValue?

    init(id: JSONValue?, method: String, params: JSONValue? = nil) {
        self.id = id
        self.method = method
        self.params = params
    }
}

/// What earlier messages of one connection settled: the protocol version an agent chose in
/// a handshake, for the versions of the protocol that open with one.
nonisolated final class AgentSession: Sendable {
    let handshakeVersion = Mutex<String?>(nil)
}

/// The Model Context Protocol, as a server of tools speaks it.
///
/// Both kinds of client are served. A client of version 2026-07-28 sends the protocol
/// version and its capabilities with every request and expects no handshake; each such
/// request is answered on its own. A client of an earlier version opens with `initialize`,
/// and the version it settles is kept for its connection, which is its server process.
nonisolated struct AgentProtocol: Sendable {
    /// The versions whose requests carry their own version, newest first.
    static let statelessVersions = ["2026-07-28"]
    /// The versions that open with a handshake, newest first.
    static let handshakeVersions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    /// Every version served, newest first: what `server/discover` and an unsupported version's error name.
    static let supportedVersions = statelessVersions + handshakeVersions
    /// The only version whose messages may come in batches: 2025-06-18 took batches out of the protocol.
    static let batchVersion = "2025-03-26"
    /// The first version whose schema lets an error leave out an `id` it could not read;
    /// before it, JSON-RPC's `"id": null` is written.
    static let optionalErrorIDVersion = "2025-11-25"
    /// The first version in which a tool can describe its answer, and give it as a value too.
    static let firstStructuredVersion = "2025-06-18"
    static let cancelledMethod = "notifications/cancelled"

    private static let versionKey = "io.modelcontextprotocol/protocolVersion"
    private static let capabilitiesKey = "io.modelcontextprotocol/clientCapabilities"
    private static let serverInfoKey = "io.modelcontextprotocol/serverInfo"

    /// How long a client may keep each result that 2026-07-28 makes cacheable (`ttlMs`, in
    /// milliseconds), and whether a cache may share it with others (`cacheScope`).
    private static let cacheHints: [String: (ttlMs: Int64, scope: String)] = [
        // The instructions name this Mac's time zone and the time of the first recording,
        // which change without notice; asking again costs one message on a local socket.
        "server/discover": (0, "private"),
        // The tools are the same for every user and change only with a new build of the app,
        // and a new build ends every connection when the app quits. An hour bounds how long
        // a client that keeps its cache across connections uses the list of an older build.
        "tools/list": (3_600_000, "public"),
    ]

    /// JSON-RPC's and the protocol's error codes.
    enum ErrorCode: Int64 {
        case parse = -32700
        case invalidRequest = -32600
        case methodNotFound = -32601
        case invalidParameters = -32602
        case unsupportedVersion = -32022
    }

    /// One element of what a line from an agent holds.
    enum Incoming: Sendable {
        /// A request or a notification, to be handled.
        case message(AgentMessage)
        /// The answer to an element that is not a message to handle, ready without work.
        case answer(Data)
    }

    /// What one line from an agent holds. The elements of a batch are answered together, in
    /// one array; any other element is answered on a line of its own. A response from the
    /// agent is no element: this server asks the agent nothing, so it has nothing to match.
    struct Line: Sendable {
        let elements: [Incoming]
        let isBatch: Bool
    }

    let tools: AgentTools
    /// The server's name and version, as the agent may show them.
    let serverInfo: JSONValue

    init(tools: AgentTools, bundle: Bundle = .main) {
        self.tools = tools
        // The server's name for agents stays the English one, whatever the app's language.
        let name = bundle.infoDictionary?["CFBundleName"] as? String ?? "Agent Server"
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        serverInfo = ["name": .string(name), "version": .string(version)]
    }

    // MARK: Reading

    /// Reads one line from an agent as JSON-RPC 2.0 and the connection's protocol version
    /// require: text that is not JSON is a parse error; JSON that is not a message is an
    /// invalid request; an array is a batch only for the version that has batches.
    func read(_ line: Data, in session: AgentSession) -> Line {
        let version = session.handshakeVersion.withLock { $0 }
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: line) else {
            return Line(elements: [.answer(Self.error(id: nil, .parse, "Each line is one JSON-RPC 2.0 message.", version: version))], isBatch: false)
        }
        guard case .array(let elements) = value else {
            let element = Self.element(value, version: version)
            // The handshake settles the version as its line is read, not when it is answered,
            // so that the lines after it are read under that version.
            if case .message(let message)? = element, message.id != nil, message.method == "initialize", !Self.isStateless(message) {
                Self.settle(message, in: session)
            }
            return Line(elements: element.map { [$0] } ?? [], isBatch: false)
        }
        guard version == Self.batchVersion, !elements.isEmpty else {
            let reason = version == Self.batchVersion ? "A batch holds at least one message." : "Send each message on a line of its own; this protocol version has no batches."
            return Line(elements: [.answer(Self.error(id: nil, .invalidRequest, reason, version: version))], isBatch: false)
        }
        return Line(elements: elements.compactMap { Self.element($0, version: version) }, isBatch: true)
    }

    /// One JSON value read as a message; `nil` for a response.
    private static func element(_ value: JSONValue, version: String?) -> Incoming? {
        func invalid(_ reason: String, id: JSONValue? = nil) -> Incoming {
            .answer(error(id: id, .invalidRequest, reason, version: version))
        }
        guard let object = value.object, object["jsonrpc"] == "2.0" else {
            return invalid("A message is a JSON object with \"jsonrpc\": \"2.0\".")
        }
        // An answer from the agent, with a result or an error, goes to no request of this
        // server, and an answer is never answered.
        if object["method"] == nil, (object["result"] != nil) != (object["error"] != nil) { return nil }
        // An identifier the answer can carry: the protocol allows strings and numbers, never null.
        let id: JSONValue?
        switch object["id"] {
        case nil: id = nil
        case .string?, .integer?, .number?: id = object["id"]
        default: return invalid("A request's id is a string or a number.")
        }
        guard let method = object["method"]?.string else { return invalid("A message names its method as a string.", id: id) }
        let params = object["params"]
        guard params == nil || params?.object != nil else { return invalid("A message's params are an object.", id: id) }
        return .message(AgentMessage(id: id, method: method, params: params))
    }

    // MARK: Answering

    /// A tool result keeps the revision from receipt of its request through the
    /// last write. Other replies carry no tool data and need no such check.
    enum Reply: Sendable {
        case fixed(Data)
        case tool(Data, revision: AgentTools.Revision, id: JSONValue, stateless: Bool)
    }

    /// The answer to a message; `nil` when it needs none.
    func reply(to message: AgentMessage, in session: AgentSession, revision: AgentTools.Revision) async -> Reply? {
        guard let id = message.id else { return nil }
        let meta = message.params?["_meta"]
        if Self.isStateless(message), let version = meta?[Self.versionKey] {
            guard let version = version.string, Self.statelessVersions.contains(version) else {
                return .fixed(Self.error(id: id, .unsupportedVersion, "Unsupported protocol version", data: [
                    "supported": .array(Self.supportedVersions.map(JSONValue.string)), "requested": version,
                ]))
            }
            guard meta?[Self.capabilitiesKey]?.object != nil else {
                return .fixed(Self.error(id: id, .invalidParameters, "Every request names the client's capabilities in _meta.\(Self.capabilitiesKey)."))
            }
            return await answer(message.method, message.params, id: id, structured: true, stateless: true, revision: revision)
        }
        if message.method == "initialize" {
            let version = Self.settle(message, in: session)
            return .fixed(Self.result(id: id, [
                "protocolVersion": .string(version),
                "capabilities": ["tools": [:]],
                "serverInfo": serverInfo,
                "instructions": .string(tools.instructions()),
            ]))
        }
        guard let version = session.handshakeVersion.withLock({ $0 }) else {
            return .fixed(Self.error(
                id: id, .invalidParameters,
                "Name the protocol version in _meta.\(Self.versionKey) (supported: \(Self.statelessVersions.joined(separator: ", "))), or open with initialize."
            ))
        }
        return await answer(message.method, message.params, id: id, structured: version >= Self.firstStructuredVersion, stateless: false, revision: revision)
    }

    /// Whether a request is of 2026-07-28's era: it names a version in `_meta`, and not one
    /// of the handshake's era.
    private static func isStateless(_ message: AgentMessage) -> Bool {
        guard let version = message.params?["_meta"]?[versionKey] else { return false }
        return !handshakeVersions.contains(version.string ?? "")
    }

    /// Settles a connection's version from its `initialize` request: the version asked for
    /// when this server has it, and otherwise the newest, as the versions with a handshake require.
    @discardableResult
    private static func settle(_ initialize: AgentMessage, in session: AgentSession) -> String {
        let asked = initialize.params?["protocolVersion"]?.string ?? ""
        let version = handshakeVersions.contains(asked) ? asked : handshakeVersions[0]
        session.handshakeVersion.withLock { $0 = version }
        return version
    }

    /// - Parameter structured: Whether the client's version knows `outputSchema` and `structuredContent`.
    private func answer(
        _ method: String, _ params: JSONValue?, id: JSONValue, structured: Bool, stateless: Bool, revision: AgentTools.Revision
    ) async -> Reply {
        var result: [String: JSONValue]
        switch method {
        case "server/discover" where stateless:
            result = [
                "supportedVersions": .array(Self.supportedVersions.map(JSONValue.string)),
                "capabilities": ["tools": [:]],
                "instructions": .string(tools.instructions()),
            ]
        // 2026-07-28 took `ping` out of the protocol; the versions with a handshake keep it.
        case "ping" where !stateless:
            result = [:]
        case "tools/list":
            let tools = AgentTools.definitions
            result = ["tools": .array(structured ? tools : tools.map { .object(($0.object ?? [:]).filter { $0.key != "outputSchema" }) })]
        case "tools/call":
            guard let name = params?["name"]?.string else {
                return .fixed(Self.error(id: id, .invalidParameters, "tools/call names a tool."))
            }
            guard AgentTools.definitions.contains(where: { $0["name"]?.string == name }) else {
                return .fixed(Self.error(id: id, .invalidParameters, "Unknown tool: \(name)"))
            }
            result = await tools.call(name, arguments: params?["arguments"]?.object ?? [:])
            if !structured { result["structuredContent"] = nil }
        default:
            return .fixed(Self.error(id: id, .methodNotFound, "Method not found: \(method)"))
        }
        let data = encode(result, method: method, id: id, stateless: stateless)
        if method == "tools/call" {
            return .tool(data, revision: revision, id: id, stateless: stateless)
        }
        return .fixed(data)
    }

    /// The reply as it is sent: a tool's result, or the refusal when it does not hold any more.
    func encoded(_ reply: Reply, holds: Bool) -> Data {
        switch reply {
        case .fixed(let data): return data
        case .tool(let data, _, let id, let stateless):
            guard !holds else { return data }
            return encode(AgentTools.changedMeanwhile, method: "tools/call", id: id, stateless: stateless)
        }
    }

    private func encode(_ value: [String: JSONValue], method: String, id: JSONValue, stateless: Bool) -> Data {
        var result = value
        if stateless {
            result["resultType"] = "complete"
            result["_meta"] = [Self.serverInfoKey: serverInfo]
            if let hint = Self.cacheHints[method], result["isError"] != true {
                result["ttlMs"] = .integer(hint.ttlMs)
                result["cacheScope"] = .string(hint.scope)
            }
        }
        return Self.result(id: id, .object(result))
    }

    private static func result(id: JSONValue, _ result: JSONValue) -> Data {
        JSONValue.object(["jsonrpc": "2.0", "id": id, "result": result]).encoded()
    }

    /// An error answer. Without an `id` (one that could not be read), the answer carries
    /// `"id": null`, as JSON-RPC 2.0 has it, for a connection settled on a version before
    /// 2025-11-25; from that version on, the schema leaves the `id` out and allows no null.
    private static func error(id: JSONValue?, _ code: ErrorCode, _ message: String, data: JSONValue? = nil, version: String? = nil) -> Data {
        var error: [String: JSONValue] = ["code": .integer(code.rawValue), "message": .string(message)]
        error["data"] = data
        var answer: [String: JSONValue] = ["jsonrpc": "2.0", "error": .object(error)]
        if let id {
            answer["id"] = id
        } else if let version, version < optionalErrorIDVersion {
            answer["id"] = .null
        }
        return JSONValue.object(answer).encoded()
    }
}
