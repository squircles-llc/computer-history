import Foundation
import Synchronization
import Testing
@testable import App

/// A change in the list of excluded apps can arrive during a read or after a
/// result is ready but before it reaches the agent.
@Suite(.temporaryFolder) struct AgentDeliveryTests {
    /// The permission check runs after the library has selected the visible
    /// handles. It never grants access to a contact store.
    private func makeTools(onRead: @escaping @Sendable (AgentExclusions) -> Void = { _ in }) async throws -> AgentTools {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: UUID().uuidString))
        let library = try Library(location: location, device: DeviceIdentity(identifier: "test-device", model: "Test"))
        let device = try await library.deviceID(identifier: "MAC", model: "Test")
        let value = InteractionValue(type: "INSendMessageIntent", bundleID: "chat", direction: "received", entities: [
            .init(role: "senderHandle", type: "PersonHandle", identifier: "sage@example.com", name: "Sage", handleType: "email")
        ])
        try await library.insert(EventRecord(
            kind: SpanRecord.interactionKind, deviceID: device, date: Date(), identifier: "message:1",
            value: StateReading.encoded(value), source: BiomeStream.messageHistory.source
        ))
        let exclusions = AgentExclusions()
        let directory = PeopleDirectory(library: library, contacts: .empty, mayReadContacts: {
            onRead(exclusions)
            return false
        })
        return AgentTools(
            library: library, spelling: .none, people: directory, semanticIndex: nil, pictureSearch: nil, reranker: nil,
            imageProvider: FrameImageProvider(location: location, clock: TestClock()), exclusions: exclusions
        )
    }

    @MainActor @Test func preferencesPublishTheRevisionBeforeNotifyingObservers() throws {
        let suite = "AgentDeliveryTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(["Chat"], forKey: "excludedBundleIDs")
        let preferences = Preferences(defaults: defaults)
        let exclusions = preferences.agentExclusions
        let original = exclusions.revision
        #expect(exclusions.current == ["Chat"])
        let notified = Mutex(false)
        let token = NotificationCenter.default.addObserver(forName: .preferencesDidChange, object: preferences, queue: nil) { _ in
            #expect(exclusions.revision == original + 1)
            #expect(exclusions.current.isEmpty)
            notified.withLock { $0 = true }
        }
        preferences.excludedBundleIDs = []
        NotificationCenter.default.removeObserver(token)
        let wasNotified = notified.withLock { $0 }
        #expect(wasNotified)
        #expect(exclusions.revision == original + 1)
        preferences.excludedBundleIDs = []
        preferences.remindsWhenPaused.toggle()
        #expect(exclusions.revision == original + 1)
    }

    @Test(arguments: [false, true])
    func aChangedExclusionInvalidatesThePendingAnswer(evenIfRestored: Bool) async throws {
        let tools = try await makeTools { exclusions in
            exclusions.set(["Chat"])
            if evenIfRestored { exclusions.set([]) }
        }
        let answer = await tools.call("people", arguments: [:])
        #expect(answer["isError"] == true)
        let text = try #require(answer["content"]?.array?.first?["text"]?.string)
        #expect(!text.contains("Sage"))
        #expect(!text.contains("sage@example.com"))
        if !evenIfRestored {
            let retry = await tools.call("people", arguments: [:])
            #expect(retry["isError"] == false)
            let result = try #require(retry["content"]?.array?.first?["text"]?.string)
            #expect(try JSONDecoder().decode(JSONValue.self, from: Data(result.utf8))["people"] == [])
        }
    }

    @Test func reapplyingTheSamePreferencesKeepsTheAnswer() async throws {
        let tools = try await makeTools { $0.set(["other"]) }
        tools.exclusions.set(["other"])
        let answer = await tools.call("people", arguments: [:])
        #expect(answer["isError"] == false)
        #expect(answer["content"]?.array?.first?["text"]?.string?.contains("Sage") == true)
    }

    @Test func anUnrelatedChangeAsksForANewRequestWithoutRepeatingTheRead() async throws {
        let reads = Mutex(0)
        let handler = AgentProtocol(tools: try await makeTools { _ in reads.withLock { $0 += 1 } })
        let exclusions = handler.tools.exclusions
        let first = try #require(await handler.reply(to: request("first"), in: AgentSession(), revision: handler.tools.revision))
        let sent = try deliver([first], using: handler) { exclusions.set(["other"]) }
        checkRefusal(sent, id: "first")
        let readsBeforeRetry = reads.withLock { $0 }
        #expect(readsBeforeRetry == 1)

        let retry = try #require(await handler.reply(to: request("again"), in: AgentSession(), revision: handler.tools.revision))
        let response = try deliver([retry], using: handler)
        #expect(response["id"] == "again")
        #expect(response["result"]?["isError"] == false)
        #expect(response["result"]?["content"]?.array?.first?["text"]?.string?.contains("Sage") == true)
    }

    private func request(_ id: JSONValue = .integer(9_007_199_254_740_993), stateless: Bool = true) -> AgentMessage {
        var params: [String: JSONValue] = ["name": "people"]
        if stateless {
            params["_meta"] = [
                "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                "io.modelcontextprotocol/clientCapabilities": [:],
            ]
        }
        return AgentMessage(id: id, method: "tools/call", params: .object(params))
    }

    private func deliver(
        _ replies: [AgentProtocol.Reply], using handler: AgentProtocol, batch: Bool = false,
        whileBlocked: (() -> Void)? = nil
    ) throws -> JSONValue {
        var bytes = Data()
        var blocked = whileBlocked
        let complete = AgentConnection.write(replies, asBatch: batch, using: handler, send: { part in
            if blocked != nil { return .blocked }
            let count = min(part.count, 13)
            bytes.append(contentsOf: part.prefix(count))
            return .sent(count)
        }, wait: {
            blocked?()
            blocked = nil
            return true
        })
        #expect(complete)
        #expect(bytes.last == UInt8(ascii: "\n"))
        #expect(!bytes.dropLast().contains(UInt8(ascii: "\n")))
        return try JSONDecoder().decode(JSONValue.self, from: bytes)
    }

    private func checkRefusal(_ reply: JSONValue, id: JSONValue) {
        #expect(reply["id"] == id)
        #expect(reply["jsonrpc"] == "2.0")
        #expect(reply["result"]?["isError"] == true)
        #expect(reply["result"]?["content"] == AgentTools.changedMeanwhile["content"])
        #expect(reply["result"]?["ttlMs"] == nil)
        #expect(reply["result"]?["cacheScope"] == nil)
        let text = String(decoding: reply.encoded(), as: UTF8.self)
        #expect(!text.contains("Sage"))
        #expect(!text.contains("sage@example.com"))
    }

    @Test func theListChangedBeforeTheTaskStarted() async throws {
        let handler = AgentProtocol(tools: try await makeTools())
        let exclusions = handler.tools.exclusions
        let original = handler.tools.revision
        exclusions.set(["chat"])
        exclusions.set([])
        let pending = try #require(await handler.reply(to: request(), in: AgentSession(), revision: original))
        let sent = try deliver([pending], using: handler)
        checkRefusal(sent, id: .integer(9_007_199_254_740_993))
        #expect(sent["result"]?["resultType"] == "complete")
        #expect(sent["result"]?["_meta"]?["io.modelcontextprotocol/serverInfo"] == handler.serverInfo)
    }

    @Test(arguments: [false, true])
    func anUnsentResultCanWaitForTheReader(restore: Bool) async throws {
        let handler = AgentProtocol(tools: try await makeTools())
        let exclusions = handler.tools.exclusions
        let pending = try #require(await handler.reply(to: request(), in: AgentSession(), revision: handler.tools.revision))
        let sent = try deliver([pending], using: handler) {
            exclusions.set(["Chat"])
            if restore { exclusions.set([]) }
        }
        checkRefusal(sent, id: .integer(9_007_199_254_740_993))
        #expect(sent["result"]?["resultType"] == "complete")
        let retry = try #require(await handler.reply(to: request(), in: AgentSession(), revision: handler.tools.revision))
        let retried = try deliver([retry], using: handler) { exclusions.set(restore ? [] : ["Chat"]) }
        #expect(retried["result"]?["isError"] == false)
        #expect(retried["result"]?["content"]?.array?.first?["text"]?.string?.contains("Sage") == restore)
    }

    @Test func aBatchRetainsItsShapeAndUnrelatedReplies() async throws {
        let handler = AgentProtocol(tools: try await makeTools())
        let session = AgentSession()
        session.handshakeVersion.withLock { $0 = AgentProtocol.batchVersion }
        let exclusions = handler.tools.exclusions
        let original = handler.tools.revision
        let early = try #require(await handler.reply(to: request("early", stateless: false), in: session, revision: original))
        let ping = try #require(await handler.reply(to: AgentMessage(id: "p", method: "ping"), in: session, revision: original))
        let invalid = AgentMessage(id: 3, method: "tools/call", params: [:])
        let error = try #require(await handler.reply(to: invalid, in: session, revision: original))
        var pending = AgentConnection.Batch(left: 5)
        for reply in [early, ping, nil, error] {
            let incomplete = pending.finish(reply)
            #expect(incomplete == nil)
        }
        exclusions.set(["chat"])
        let late = try #require(await handler.reply(to: request(4, stateless: false), in: session, revision: original))
        let finished = pending.finish(late)
        let ready = try #require(finished)
        let batch = try deliver(ready, using: handler, batch: true)
        let answers = try #require(batch.array)
        try #require(answers.count == 4)
        checkRefusal(answers[0], id: "early")
        #expect(answers[0]["result"]?["resultType"] == nil)
        #expect(answers[1] == ["jsonrpc": "2.0", "id": "p", "result": [:]])
        #expect(answers[2]["error"]?["code"] == -32602)
        checkRefusal(answers[3], id: 4)
    }

    @Test(arguments: [true, false], [true, false])
    func aPartialLineCannotBeReplaced(withTool: Bool, batch: Bool) async throws {
        let handler = AgentProtocol(tools: try await makeTools())
        let session = AgentSession()
        session.handshakeVersion.withLock { $0 = AgentProtocol.batchVersion }
        let exclusions = handler.tools.exclusions
        let message = withTool ? request(1, stateless: false) : AgentMessage(id: 1, method: "ping")
        let reply = try #require(await handler.reply(to: message, in: session, revision: handler.tools.revision))
        let ping = try #require(await handler.reply(to: AgentMessage(id: 2, method: "ping"), in: session, revision: handler.tools.revision))
        var bytes = Data()
        var changed = false
        // A batch is one line. Even a prefix containing only a ping cannot
        // be replaced with a new line when a later item holds tool data.
        let complete = AgentConnection.write(batch ? [ping, reply] : [reply], asBatch: batch, using: handler, send: { part in
            if bytes.isEmpty {
                bytes.append(contentsOf: part.prefix(5))
                return .sent(5)
            }
            if !changed { return .blocked }
            bytes.append(contentsOf: part)
            return .sent(part.count)
        }, wait: {
            exclusions.set(["chat"])
            if batch { exclusions.set([]) }
            changed = true
            return true
        })
        #expect(changed)
        if withTool {
            #expect(!complete)
            #expect(bytes.count == 5)
        } else {
            #expect(complete)
            let value = try JSONDecoder().decode(JSONValue.self, from: bytes)
            #expect((batch ? value.array?.first : value)?["result"] == [:])
        }
    }

    @Test func aRefusalCanFinishAcrossAnotherChange() async throws {
        let handler = AgentProtocol(tools: try await makeTools())
        let exclusions = handler.tools.exclusions
        let session = AgentSession()
        session.handshakeVersion.withLock { $0 = AgentProtocol.batchVersion }
        let tool = try #require(await handler.reply(to: request("9007199254740993", stateless: false), in: session, revision: handler.tools.revision))
        let ping = try #require(await handler.reply(to: AgentMessage(id: "p", method: "ping"), in: session, revision: handler.tools.revision))
        var bytes = Data()
        var waits = 0
        var attempts = 0
        let complete = AgentConnection.write([tool, ping], asBatch: true, using: handler, send: { part in
            attempts += 1
            if attempts == 1 { return .interrupted }
            if waits == 0 { return .blocked }
            if bytes.isEmpty {
                bytes.append(contentsOf: part.prefix(3))
                return .sent(3)
            }
            if waits == 1 { return .blocked }
            bytes.append(contentsOf: part)
            return .sent(part.count)
        }, wait: {
            waits += 1
            exclusions.set(waits == 1 ? ["chat"] : [])
            return true
        })
        #expect(complete)
        #expect(attempts == 5)
        #expect(waits == 2)
        let values = try #require(try JSONDecoder().decode(JSONValue.self, from: bytes).array)
        try #require(values.count == 2)
        checkRefusal(values[0], id: "9007199254740993")
        #expect(values[1]["result"] == [:])
    }

    @Test func aFailedTransferEndsTheLine() async throws {
        let handler = AgentProtocol(tools: try await makeTools())
        let pending = try #require(await handler.reply(to: request(), in: AgentSession(), revision: handler.tools.revision))
        for result in [UnixSocket.Transfer.failed, .blocked, .sent(0)] {
            let complete = AgentConnection.write([pending], asBatch: false, using: handler, send: { _ in result }, wait: { false })
            #expect(!complete)
        }
    }
}
