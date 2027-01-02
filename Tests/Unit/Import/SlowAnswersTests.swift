import CoreAudio
import Foundation
import Synchronization
import Testing
@testable import App

/// macOS has not yet said under which other identifiers an excluded app is known, or for which
/// app a process plays. What is not known to be of an excluded app is recorded and given to agents;
/// once it is known, it is left out. Only a deletion waits, and is not said to be done.
@Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct SlowAnswersTests {
    /// Answers about an app that come only once the test lets them.
    private final class SlowAnswers: Sendable {
        private let gate = DispatchSemaphore(value: 0)
        let counterparts: AppCounterparts

        init(_ answer: [String]?) throws {
            let gate = gate
            counterparts = AppCounterparts(
                defaults: try #require(UserDefaults(suiteName: "SlowAnswersTests-\(UUID().uuidString)")),
                read: { _ in
                    gate.wait()
                    gate.signal()
                    return answer
                },
                patience: .milliseconds(50)
            )
        }

        /// Lets the answers come, and returns once one was announced.
        func arrive() async {
            let announced = NotificationCenter.default.notifications(named: AppCounterparts.didChangeNotification, object: counterparts)
            gate.signal()
            _ = await announced.makeAsyncIterator().next()
        }

        deinit { gate.signal() }
    }

    private static let app = "com.example.Chat"
    private static let phoneApp = "com.example.chat-phone"
    private let date = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private func makeLibrary(_ counterparts: AppCounterparts = .shared) async throws -> Library {
        let location = LibraryLocation(directory: TemporaryFolder.current.appending(path: "SlowAnswersTests-\(UUID().uuidString)"))
        return try Library(location: location, device: DeviceIdentity(identifier: "test-device", model: "Test"), counterparts: counterparts)
    }

    /// A message in the app as the phone names it.
    private func insertMessage(in library: Library) async throws {
        let value = InteractionValue(type: "INSendMessageIntent", bundleID: Self.phoneApp, direction: "received", entities: [
            .init(role: "senderHandle", type: "PersonHandle", identifier: "sage@example.com", name: "Sage", handleType: "email")
        ])
        try await library.insert(EventRecord(
            kind: SpanRecord.interactionKind, deviceID: try await library.deviceID(identifier: "phone", model: "Test"), date: date,
            identifier: "message:1", value: StateReading.encoded(value), source: BiomeStream.messageHistory.source
        ))
        try await library.commit()
    }

    /// The request stays until the other identifiers are known, and then takes what is recorded under them.
    @Test func aDeletionIsNotDoneBeforeTheAppsOtherIdentifiersAreKnown() async throws {
        let answers = try SlowAnswers([Self.phoneApp])
        let library = try await makeLibrary(answers.counterparts)
        try await insertMessage(in: library)
        #expect(try await library.holdsRecordings(ofApps: [Self.app]))
        #expect(await !library.deleteRecordings(ofApps: [Self.app]).isComplete)
        #expect(try await library.pendingDeletions().count == 1)

        await answers.arrive()
        #expect(try await library.runDeletions().values.allSatisfy(\.isComplete))
        #expect(try await library.pendingDeletions().isEmpty)
        #expect(try await !library.holdsRecordings(ofApps: [Self.phoneApp]))
        try await library.close()
    }

    /// Agents get what is known so far. An answer begun before the other identifiers were known is
    /// not sent after, and the next leaves out what is recorded under them.
    @Test func anAgentIsAnsweredWithWhatIsKnown() async throws {
        let answers = try SlowAnswers([Self.phoneApp])
        let library = try await makeLibrary()
        try await insertMessage(in: library)
        let exclusions = AgentExclusions(counterparts: answers.counterparts)
        exclusions.set([Self.app])
        let tools = AgentTools(
            library: library, spelling: .none, people: PeopleDirectory(library: library, contacts: .empty, mayReadContacts: { false }), semanticIndex: nil,
            pictureSearch: nil, reranker: nil, imageProvider: FrameImageProvider(location: library.location, clock: TestClock()), exclusions: exclusions
        )
        let before = tools.revision
        let early = await tools.call("people", arguments: [:])
        #expect(early["isError"] == false)
        #expect(try String(decoding: JSONEncoder().encode(early), as: UTF8.self).contains("Sage"))

        await answers.arrive()
        #expect(tools.ifCurrent(before) { true } == nil)
        let answer = await tools.call("people", arguments: [:])
        #expect(answer["isError"] == false)
        #expect(try !String(decoding: JSONEncoder().encode(answer), as: UTF8.self).contains("Sage"))
        try await library.close()
    }

    /// A deletion of apps takes the files that no row names only when the user chose so, and of
    /// those none from after its moment and none that a row names by the time it runs.
    @Test(arguments: [false, true]) func filesOfUnknownAppsGoOnlyWhenChosen(_ isChosen: Bool) async throws {
        let library = try await makeLibrary()
        let location = library.location
        func file(_ id: Int64, at date: Date) throws -> URL {
            let file = location.chunkURL(relativePath: location.chunkRelativePath(id: id, startDate: date))
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data([4]).write(to: file)
            try FileManager.default.setAttributes([.creationDate: date, .modificationDate: date], ofItemAtPath: file.path)
            return file
        }
        #expect(try await !library.mayHoldUnnamedFiles(before: .distantFuture))
        let unknown = try file(70, at: date), later = try file(71, at: date + 7 * 86_400), named = try file(72, at: date)
        #expect(try await library.mayHoldUnnamedFiles(before: date + 86_400))
        #expect(try await !library.mayHoldUnnamedFiles(before: date - 7 * 86_400))
        let id = try await library.requestDeletion(ofApps: ["excluded"], at: date + 86_400, takingUnnamedFiles: isChosen)
        try await library.insert(ChunkRecord(
            id: 72, relativePath: String(named.path.dropFirst(location.chunksDirectory.path.count + 1)), displayID: 1, width: 10, height: 10, startDate: date
        ))
        #expect(try await library.runDeletions()[id]?.isComplete == true)
        #expect(FileManager.default.fileExists(atPath: unknown.path) == !isChosen)
        #expect(FileManager.default.fileExists(atPath: later.path))
        #expect(FileManager.default.fileExists(atPath: named.path))
        try await library.close()
    }

    /// A folder of recordings that cannot be read may hold files of any request.
    @Test func aFolderThatCannotBeReadIsNotTakenAsEmpty() async throws {
        let library = try await makeLibrary()
        let folder = library.location.chunksDirectory.appending(path: "2026-01")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path) }
        #expect(await library.deleteAll().problem == .filesNotRemoved)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        #expect(try await library.runDeletions().values.allSatisfy(\.isComplete))
        try await library.close()
    }

    /// A file recorded after the request's moment is none that it could have taken.
    @Test func aFileFromAfterTheRequestIsNotSaidToBeLeft() async throws {
        let library = try await makeLibrary()
        let file = library.location.chunkURL(relativePath: library.location.chunkRelativePath(id: 70, startDate: date))
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([4]).write(to: file)
        try FileManager.default.setAttributes([.creationDate: date, .modificationDate: date], ofItemAtPath: file.path)
        let id = try await library.requestDeletion(ofApps: ["excluded"], at: date - 7 * 86_400)
        #expect(try await library.runDeletions()[id]?.isComplete == true)
        try await library.close()
    }

    /// The services finish a deletion by themselves once the app has answered.
    @MainActor @Test(.timeLimit(.minutes(1))) func theDeletionGoesOnByItselfOnceTheAppIsIdentified() async throws {
        let answers = try SlowAnswers([Self.phoneApp])
        let library = try await makeLibrary(answers.counterparts)
        try await insertMessage(in: library)
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "SlowAnswersTests-\(UUID().uuidString)")))
        let services = await AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: .test())
        _ = await services.deleteRecordings(ofApps: [Self.app])
        // No alert tells of it: the app shows as being deleted until all of it is gone.
        #expect(try await library.untoldDeletionProblems().isEmpty)
        #expect(services.appsBeingDeleted == [Self.app.lowercased()])
        #expect(try await library.holdsRecordings(ofApps: [Self.phoneApp]))
        await answers.arrive()
        while try await !library.pendingDeletions().isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        while !services.appsBeingDeleted.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
        #expect(try await library.untoldDeletionProblems().isEmpty)
        #expect(try await !library.holdsRecordings(ofApps: [Self.phoneApp]))
        await services.activity.shutDown()
        try await library.close()
    }

    /// A process whose app is not known yet is recorded with the Mac's own sound. Once the app is
    /// known, that is announced and kept, and the process goes to its app, or to none when that is excluded.
    @Test(.timeLimit(.minutes(1))) func aProcessIsRecordedUntilItsAppIsKnownToBeExcluded() async {
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let path = "/Volumes/\(UUID().uuidString)/Chat.app/Contents/MacOS/Chat"
        let read: @Sendable (URL) -> String? = { _ in
            gate.wait()
            return Self.app
        }
        func assignment(_ bundleID: String?, excluding apps: Set<String>) -> [SoundSource: [AudioObjectID]] {
            let owner = AudioProcess.Owner(processID: 100, bundleID: nil, app: .init(processID: 100, bundleID: bundleID))
            return AudioCaptureController.assignment([(10, owner)], ownProcessID: 999, excluding: ExcludedApps(apps, counterparts: { _ in nil }))
        }
        let before = ResponsibleApp.appBundleID(ofExecutable: path, read: read)
        #expect(before == nil)
        #expect(assignment(before, excluding: [Self.app]) == [.system: [10]])

        let announced = NotificationCenter.default.notifications(named: ResponsibleApp.didIdentifyNotification)
        gate.signal()
        _ = await announced.makeAsyncIterator().next()
        var after: String?
        while after == nil {
            after = ResponsibleApp.appBundleID(ofExecutable: path, read: read)
            await Task.yield()
        }
        #expect(assignment(after, excluding: [Self.app]).isEmpty)
        #expect(assignment(after, excluding: []) == [.application(Self.app): [10]])
    }
}
