import Foundation
import Synchronization

/// One JSON-RPC message from an agent.
nonisolated struct AgentMessage: Sendable {
    /// `nil` for a notification.
    let id: JSONValue?
    /// `nil` for a response, which an agent does not send to a server.
    let method: String?
    let params: JSONValue?

    struct Malformed: Error {}

    init(_ line: Data) throws {
        guard let value = try? JSONDecoder().decode(JSONValue.self, from: line), value["jsonrpc"] == "2.0" else { throw Malformed() }
        id = value["id"]
        method = value["method"]?.string
        params = value["params"]
    }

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
    static let cancelledMethod = "notifications/cancelled"

    private static let versionKey = "io.modelcontextprotocol/protocolVersion"
    private static let capabilitiesKey = "io.modelcontextprotocol/clientCapabilities"
    private static let serverInfoKey = "io.modelcontextprotocol/serverInfo"

    /// JSON-RPC's and the protocol's error codes.
    enum ErrorCode: Int {
        case parse = -32700
        case invalidRequest = -32600
        case methodNotFound = -32601
        case invalidParameters = -32602
        case unsupportedVersion = -32022
    }

    let tools: AgentTools
    /// The server's name and version, as the agent may show them.
    let serverInfo: JSONValue

    init(tools: AgentTools, bundle: Bundle = .main) {
        self.tools = tools
        let name = bundle.object(forInfoDictionaryKey: "CFBundleName") as? String ?? "Agent Server"
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        serverInfo = ["name": .string(name), "version": .string(version)]
    }

    /// The answer to a message, as one line of JSON; `nil` when it needs none.
    func reply(to message: AgentMessage, in session: AgentSession) async -> Data? {
        guard let method = message.method else { return nil }
        guard let id = message.id else { return nil }
        let meta = message.params?["_meta"]
        if let version = meta?[Self.versionKey] {
            guard let version = version.string, Self.statelessVersions.contains(version) else {
                return Self.error(id: id, .unsupportedVersion, "Unsupported protocol version", data: [
                    "supported": .array(Self.statelessVersions.map(JSONValue.string)), "requested": version,
                ])
            }
            guard meta?[Self.capabilitiesKey]?.object != nil else {
                return Self.error(id: id, .invalidParameters, "Every request names the client's capabilities in _meta.\(Self.capabilitiesKey).")
            }
            return await answer(method, message.params, id: id, stateless: true)
        }
        if method == "initialize" {
            let asked = message.params?["protocolVersion"]?.string ?? ""
            let version = Self.handshakeVersions.contains(asked) ? asked : Self.handshakeVersions[0]
            session.handshakeVersion.withLock { $0 = version }
            return Self.result(id: id, [
                "protocolVersion": .string(version),
                "capabilities": ["tools": [:]],
                "serverInfo": serverInfo,
                "instructions": .string(await tools.instructions()),
            ])
        }
        guard session.handshakeVersion.withLock({ $0 }) != nil else {
            return Self.error(
                id: id, .invalidParameters,
                "Name the protocol version in _meta.\(Self.versionKey) (supported: \(Self.statelessVersions.joined(separator: ", "))), or open with initialize."
            )
        }
        return await answer(method, message.params, id: id, stateless: false)
    }

    private func answer(_ method: String, _ params: JSONValue?, id: JSONValue, stateless: Bool) async -> Data {
        var result: [String: JSONValue]
        switch method {
        case "server/discover" where stateless:
            result = [
                "supportedVersions": .array(Self.statelessVersions.map(JSONValue.string)),
                "capabilities": ["tools": [:]],
                "instructions": .string(await tools.instructions()),
            ]
        case "ping":
            result = [:]
        case "tools/list":
            result = ["tools": .array(AgentTools.definitions)]
        case "tools/call":
            guard let name = params?["name"]?.string else {
                return Self.error(id: id, .invalidParameters, "tools/call names a tool.")
            }
            guard AgentTools.definitions.contains(where: { $0["name"]?.string == name }) else {
                return Self.error(id: id, .invalidParameters, "Unknown tool: \(name)")
            }
            result = await tools.call(name, arguments: params?["arguments"]?.object ?? [:])
        default:
            return Self.error(id: id, .methodNotFound, "Method not found: \(method)")
        }
        if stateless {
            result["resultType"] = "complete"
            result["_meta"] = [Self.serverInfoKey: serverInfo]
        }
        return Self.result(id: id, .object(result))
    }

    static func parseError() -> Data {
        error(id: .null, .parse, "Each line is one JSON-RPC 2.0 message.")
    }

    private static func result(id: JSONValue, _ result: JSONValue) -> Data {
        JSONValue.object(["jsonrpc": "2.0", "id": id, "result": result]).encoded()
    }

    private static func error(id: JSONValue, _ code: ErrorCode, _ message: String, data: JSONValue? = nil) -> Data {
        var error: [String: JSONValue] = ["code": .number(Double(code.rawValue)), "message": .string(message)]
        error["data"] = data
        return JSONValue.object(["jsonrpc": "2.0", "id": id, "error": .object(error)]).encoded()
    }
}
