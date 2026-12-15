import AppKit
import ApplicationServices
import Foundation
import ObjectiveC
import Synchronization
import Testing
@testable import App

/// AppKit's accessibility code of this app runs on the main thread only. A request of the
/// Accessibility API that turns out to concern the asking process is answered inside it, on
/// the asking thread, and the system decides whether it does, not the caller. So the app
/// makes no such request about other apps at all, and holds no code that could: the tool
/// inside it, built apart from it, makes them.
@Suite(.serialized, .timeLimit(.minutes(2)), .endsInTime) struct AccessibilityBoundaryTests {
    /// Where the app's own sources use the Accessibility API as a client, with the reason
    /// each may. There is no other place, in any folder.
    private static let allowed: [String: Set<String>] = [
        // Whether the system trusts this process: asks no app anything.
        "Sources/Permissions/Permission.swift": ["AXIsProcessTrusted", "AXIsProcessTrustedWithOptions"],
        // The app's own element, by its own process number, asked on the main actor to come
        // to the front: answered in this process on the main thread.
        "Sources/Interface/Foreground.swift": ["AXUIElementCreateApplication", "AXUIElementSetAttributeValue"],
    ]
    /// The requests of the Accessibility API that the app's own code may link: those of `allowed`.
    private static let linked: Set<String> = ["_AXUIElementCreateApplication", "_AXUIElementSetAttributeValue"]
    /// The folder of the tool's own code.
    private static let toolFolders = ["Packages/AccessibilityHelper/Sources", "Packages/AccessibilityHelper/Main"]

    /// Every folder whose files are compiled into the app, as the project lists them.
    private static func appFolders() throws -> [String] {
        let project = try String(contentsOf: RepositoryFolder.url.appending(path: "App.xcodeproj/project.xcproj"), encoding: .utf8)
        let folders = project.split(separator: "\n").compactMap { line -> String? in
            guard let found = line.firstMatch(of: /"kind": "folder", "path": "([^"]+)", "target-membership": \[([^\]]*)\]/),
                  found.2.contains("\"App\""), found.1 != "Resources" else { return nil }
            return String(found.1)
        }
        #expect(folders.contains("Sources") && folders.contains("Packages/AccessibilityHelper/Shared") && folders.count >= 5)
        #expect(Set(folders).isDisjoint(with: toolFolders))
        return folders
    }

    private static func sources(in folders: [String]) throws -> [(path: String, lines: [Substring])] {
        let root = RepositoryFolder.url.standardizedFileURL.path(percentEncoded: false)
        return try folders.flatMap { folder in
            let files = try #require(FileManager.default.enumerator(at: RepositoryFolder.url.appending(path: folder), includingPropertiesForKeys: nil))
                .compactMap { $0 as? URL }.filter { ["swift", "m", "mm", "c", "cpp", "h"].contains($0.pathExtension) }
            return try files.map { file in
                let whole = file.standardizedFileURL.path(percentEncoded: false)
                let path = String(whole.dropFirst(root.count).drop { $0 == "/" })
                let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
                return (path, lines.filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") })
            }
        }
    }

    /// The names of the Accessibility API's client functions in a line, also inside a text,
    /// as a function looked up by its name would have it.
    private static func uses(in lines: [Substring]) -> Set<String> {
        Set(lines.flatMap { $0.matches(of: /_?AX(?:UIElement|Observer|Value|IsProcessTrusted)[A-Za-z]*/).map { String($0.output) } })
    }

    @Test func noSourceOfTheAppUsesTheAccessibilityAPIAsAClient() throws {
        let sources = try Self.sources(in: Self.appFolders())
        #expect(sources.count > 50)
        let found = sources.flatMap { source in Self.uses(in: source.lines).subtracting(Self.allowed[source.path] ?? []).sorted().map { "\(source.path): \($0)" } }
        #expect(found.isEmpty, "The Accessibility API is used in the app: \(found)")
        // The search finds the uses there are: those of the tool.
        #expect(try Self.sources(in: Self.toolFolders).reduce(0) { $0 + Self.uses(in: $1.lines).count } > 5)
    }

    /// The one request the app makes of the Accessibility API is about itself, and AppKit
    /// answers it inside the app on the asking thread. So it is made on the main actor, and
    /// the compiler holds it there: the function that makes it is typed as the main actor's,
    /// and nothing in its file leaves the main actor.
    @Test func theAppsRequestAboutItselfIsMadeOnTheMainActor() throws {
        let foreground = try #require(try Self.sources(in: ["Sources/Interface"]).first { $0.path == "Sources/Interface/Foreground.swift" }).lines
            .map { $0.trimmingCharacters(in: .whitespaces) }
        #expect(foreground.contains("var makeFrontmost: @MainActor () -> Bool"))
        // Both requests are the first lines of that function, about this process.
        let start = try #require(foreground.firstIndex(of: "makeFrontmost: {"))
        #expect(foreground[start + 1] == "let application = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)")
        #expect(foreground[start + 2] == "let result = AXUIElementSetAttributeValue(application, kAXFrontmostAttribute as CFString, kCFBooleanTrue)")
        #expect(foreground.filter { $0.contains("AXUIElement") }.count == 2)
        let leaving = ["nonisolated", "Task.detached", "DispatchQueue", "Thread", "@Sendable", "@unchecked", "@concurrent", "OperationQueue"]
        let found = foreground.filter { line in leaving.contains { line.contains($0) } }
        #expect(found.isEmpty, "\(found)")
    }

    /// Whether a file is machine code, by its first bytes: a Mach-O file of either byte
    /// order, or several of them for several kinds of processor.
    private static func isMachineCode(_ file: URL) throws -> Bool {
        guard try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]).isRegularFile == true else { return false }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let head = try handle.read(upToCount: 4) ?? Data()
        guard head.count == 4 else { return false }
        let magic = head.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        return [0xFEED_FACF, 0xCFFA_EDFE, 0xFEED_FACE, 0xCEFA_EDFE, 0xCAFE_BABE, 0xBEBA_FECA].contains(magic)
    }

    /// Whether a file is a program, machine code that a process can be started from, and
    /// not a library.
    private static func isProgram(_ file: URL) throws -> Bool {
        guard try isMachineCode(file) else { return false }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var head = try handle.read(upToCount: 20) ?? Data()
        guard head.count == 20 else { return false }
        // A file for several processors begins with a list of them, in the other byte
        // order: the first one's header is at the place the list gives.
        if [0xCAFE_BABE, 0xBEBA_FECA].contains(head.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }) {
            let offset = head.withUnsafeBytes { UInt32(bigEndian: $0.loadUnaligned(fromByteOffset: 16, as: UInt32.self)) }
            try handle.seek(toOffset: UInt64(offset))
            head = try handle.read(upToCount: 20) ?? Data()
            guard head.count == 20 else { return false }
        }
        // The kind of file in a header: 2 is a program (`MH_EXECUTE`).
        return head.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 12, as: UInt32.self) } == 2
    }

    /// The symbols a file of machine code takes from the system, as `nm` lists them.
    private static func symbolsTaken(by file: URL) throws -> Set<String> {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/nm")
        process.arguments = ["-u", "-arch", "all", file.path(percentEncoded: false)]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let listed = String(decoding: output.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        // A file that could not be read is not a file that takes nothing.
        try #require(process.terminationStatus == 0, "nm could not read \(file.lastPathComponent)")
        return Set(listed.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) })
    }

    /// The tool is not beside the app's executable. From there it would have the app as its
    /// bundle, and Launch Services would list it as a second running copy of the app.
    @Test func theToolIsNoSecondCopyOfTheApp() throws {
        let tool = try #require(AccessibilityReader.Launch.executable(in: .main))
        let folder = try #require(Bundle.main.executableURL).deletingLastPathComponent()
        #expect(tool.deletingLastPathComponent().lastPathComponent == "Helpers")
        #expect(tool.deletingLastPathComponent().standardizedFileURL != folder.standardizedFileURL)
        #expect(Bundle.main.url(forAuxiliaryExecutable: AccessibilityReader.Launch.executableName) == nil)
        // The app's executable is the only program in its folder.
        let programs = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { try Self.isProgram($0) }
        #expect(programs.map(\.lastPathComponent) == [try #require(Bundle.main.executableURL).lastPathComponent])
    }

    /// The app's own machine code holds no request of the Accessibility API but the one it
    /// makes about itself: whatever its sources say, whichever way a function is named or
    /// passed on, nothing in the app can ask another app. The tool inside it holds them, and
    /// is no app: it loads no interface that a request could come back to.
    @Test func theAppsCodeHoldsNoRequestOfTheAccessibilityAPI() throws {
        let folder = try #require(Bundle.main.executableURL).deletingLastPathComponent()
        let tool = try #require(AccessibilityReader.Launch.executable(in: .main))
        // Everything the app loads of its own: its executables, and the libraries in it.
        let frameworks = Bundle.main.privateFrameworksURL.flatMap { FileManager.default.enumerator(at: $0, includingPropertiesForKeys: [.isRegularFileKey]) }
        let libraries = try (frameworks?.compactMap { $0 as? URL } ?? []).filter { try Self.isMachineCode($0) }
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            .filter { $0.lastPathComponent != tool.lastPathComponent }.filter { try Self.isMachineCode($0) } + libraries
        #expect(!files.isEmpty)
        var requests: Set<String> = []
        var count = 0
        for file in files {
            let taken = try Self.symbolsTaken(by: file)
            count += taken.count
            requests.formUnion(taken.filter { $0.hasPrefix("_AXUIElement") || $0.hasPrefix("_AXObserver") || $0.hasPrefix("__AXUIElement") })
        }
        // The app's code is among the files, with what it takes from the system.
        #expect(count > 1000)
        #expect(requests.subtracting(Self.linked).isEmpty, "The app's code holds requests of the Accessibility API: \(requests.sorted())")
        let ofTool = try Self.symbolsTaken(by: tool)
        #expect(ofTool.contains("_AXUIElementCopyAttributeValue") && ofTool.contains("_AXUIElementCopyElementAtPosition"))
        #expect(!ofTool.contains { $0.contains("NSApplication") || $0.contains("NSWindow") })
        let imports = try Self.sources(in: Self.toolFolders + ["Packages/AccessibilityHelper/Shared"]).flatMap { source in
            source.lines.filter { $0.hasPrefix("import ") }.map { String($0) }
        }
        #expect(Set(imports).isSubset(of: ["import ApplicationServices", "import CoreGraphics", "import Foundation", "import OSLog", "import Synchronization"]), "\(Set(imports))")
    }

    /// The questions a process of the test's own was asked.
    private final class Questions: Sendable {
        let asked = Mutex<[AccessibilityQuestion]>([])
        var all: [AccessibilityQuestion] { asked.withLock { $0 } }
    }

    /// A process of the test's own in place of the tool: it notes each question and
    /// answers with `answer`, or not at all.
    private static func launch(noting questions: Questions, answer: @escaping @Sendable (AccessibilityQuestion) -> AccessibilityAnswer?) -> AccessibilityReader.Launch {
        AccessibilityReader.Launch {
            var toProcess: [Int32] = [0, 0], fromProcess: [Int32] = [0, 0]
            precondition(pipe(&toProcess) == 0 && pipe(&fromProcess) == 0)
            let (input, output) = (toProcess[0], fromProcess[1])
            startThread {
                while let request = AccessibilityChannel.read(AccessibilityChannel.Request.self, from: input) {
                    questions.asked.withLock { $0.append(request.question) }
                    guard let answer = answer(request.question) else { continue }
                    _ = AccessibilityChannel.write(AccessibilityChannel.Reply(number: request.number, outcome: .answer(answer)), to: output)
                }
                close(input)
                close(output)
            }
            return AccessibilityRun.Started(name: "test", questions: toProcess[1], answers: fromProcess[0]) {}
        }
    }

    /// The app's own way to ask about the keyboard and about a point, as the recorder of
    /// input is given it, asks the accessibility process and nothing else: with a process of
    /// the test's own, the answers are that process's.
    @Test(.timeLimit(.minutes(1))) func theAppsQuestionsAboutTheKeyboardAndAPointGoToTheProcess() async throws {
        let asked = Questions()
        let subrole = Mutex<String?>(AccessibilityFocus.secureTextFieldSubrole)
        let application = Mutex(AccessibilityApplication.app(bundleID: "com.example.editor", name: "Editor"))
        let launch = Self.launch(noting: asked) { question in
            if case .element = question {
                return .element(AccessibilityElement(process: 4242, application: application.withLock { $0 }, role: "AXButton", title: "Send", window: "Message"))
            }
            return .focus(AccessibilityFocus(process: 4242, application: application.withLock { $0 }, subrole: subrole.withLock { $0 }))
        }
        let reader = AccessibilityReader(launch: launch, clock: TestAccessibilityClock().clock) { true }
        let context = InputContext.real(reader: reader, isAccessibilityAllowed: { true }, isSecureInputOn: { false })
        // The process has answered once: a question about the moment is given to it.
        _ = await reader.isPermitted()
        // The app is the one the process names in its answer. Nothing is looked up here:
        // the answer's process is none that runs.
        #expect(await context.keyboard([]) { false }.value == .answered(.value(KeyboardTarget(isSecret: true, hasElement: true, bundleID: "com.example.editor"))))
        subrole.withLock { $0 = nil }
        #expect(await context.keyboard([]) { false }.value == .answered(.value(KeyboardTarget(hasElement: true, bundleID: "com.example.editor"))))
        guard case .answered(.value(let found)) = await context.element(CGPoint(x: 3, y: 4), [], { false }).value else {
            Issue.record("The element was told as excluded.")
            return
        }
        #expect(found.role == "AXButton" && found.title == "Send" && found.window == "Message")
        #expect(found.bundleID == "com.example.editor" && found.applicationName == "Editor")
        #expect(asked.all == [.permission, .focus(readsSelection: false), .focus(readsSelection: false), .element(x: 3, y: 4)])
        // A process that is no running app: the element is known, and it is of no app.
        application.withLock { $0 = .noApp }
        #expect(await context.keyboard([]) { false }.value == .answered(.value(KeyboardTarget(hasElement: true))))
        // An app that could not be read is not known: that is no answer, for a key and
        // for a press, and not an element of no app.
        application.withLock { $0 = .unknown }
        #expect(await context.keyboard([]) { false }.value == .unanswered)
        #expect(await context.element(CGPoint(x: 3, y: 4), []) { false }.value == .unanswered)
    }

    /// Secure input is looked at again when the answer about the selection has come: when
    /// it came on while the question waited, the keyboard went to a field that takes a
    /// secret, and what was read may be selected in it. A field that turns secure input on
    /// need not say that it is a password field.
    @Test(.timeLimit(.minutes(1)), arguments: [false, true]) func noSelectionIsKeptWhenSecureInputCameOnWhileItWasAskedFor(comesOn: Bool) async throws {
        let isOn = Mutex(false)
        let launch = Self.launch(noting: Questions()) { question in
            guard case .focus(readsSelection: true, _) = question else { return .permitted }
            // The question has been put and is not answered yet.
            isOn.withLock { $0 = comesOn }
            return .focus(AccessibilityFocus(process: 4242, application: .app(bundleID: "com.example.editor", name: "Editor"), role: "AXTextArea", selection: "chosen"))
        }
        let reader = AccessibilityReader(launch: launch, clock: TestAccessibilityClock().clock) { true }
        let source = SelectionStateSource(
            reader: reader, isAccessibilityAllowed: { true }, isSecureInputOn: { isOn.withLock { $0 } }, excludedProcesses: { _ in [] }
        )
        _ = await reader.isPermitted()
        let texts = try await source.read().map { try JSONDecoder().decode(SelectionStateSource.Value.self, from: Data($0.value.utf8)).text }
        #expect(texts == (comesOn ? [] : ["chosen"]))
    }

    /// The process is told which processes are of excluded apps, and the app takes its
    /// word that an element is of one of them: nothing of the element comes to the app.
    @Test(.timeLimit(.minutes(1))) func theProcessIsToldWhichProcessesAreExcluded() async throws {
        let asked = Questions()
        let launch = Self.launch(noting: asked) { question in
            if case .element(_, _, let excluded) = question, excluded.contains(77) { return .excluded }
            return .element(AccessibilityElement(process: nil, role: "AXButton"))
        }
        let excludedApps = ExcludedApps(["com.example.vault"])
        let reader = AccessibilityReader(launch: launch, clock: TestAccessibilityClock().clock) { true }
        let context = InputContext.real(
            reader: reader, isAccessibilityAllowed: { true }, isSecureInputOn: { false },
            excludedProcesses: { $0 == excludedApps ? [77] : [] }
        )
        _ = await reader.isPermitted()
        #expect(await context.element(CGPoint(x: 3, y: 4), context.excludedProcesses(excludedApps)) { false }.value == .answered(.excluded))
        #expect(await context.element(CGPoint(x: 3, y: 4), []) { false }.value != .answered(.excluded))
        #expect(asked.all == [.permission, .element(x: 3, y: 4, excluded: [77]), .element(x: 3, y: 4)])
        // The processes of the apps that run now: this one, when it is excluded.
        let own = try #require(Bundle.main.bundleIdentifier)
        #expect(await InputContext.excludedProcesses(ExcludedApps([own])).contains(ProcessInfo.processInfo.processIdentifier))
        #expect(await InputContext.excludedProcesses(.none).isEmpty)
    }

    /// When the process does not answer, the app asks nothing itself: what is typed counts
    /// as a secret and is not kept, and nothing is known of the point, whose press is
    /// recorded without it. Without the permission nothing is asked at all.
    @Test(.timeLimit(.minutes(1))) func withoutAnAnswerTheAppAsksNothingItself() async throws {
        let asked = Questions()
        let silent = AccessibilityReader(launch: Self.launch(noting: asked) { _ in nil }, clock: TestAccessibilityClock().clock) { true }
        let context = InputContext.real(reader: silent, isAccessibilityAllowed: { true }, isSecureInputOn: { false })
        #expect(await context.keyboard([]) { false }.value == .unanswered)
        #expect(await context.element(.zero, []) { false }.value == .unanswered)
        // A process that has not answered yet is given the reader's own question, and none
        // about the moment.
        try await wait(until: "the process has a question") { !asked.all.isEmpty }
        #expect(asked.all == [.permission])
        let count = asked.all.count
        let refused = InputContext.real(reader: silent, isAccessibilityAllowed: { false }, isSecureInputOn: { false })
        // Without the permission nothing is known of a field: what is typed is not kept.
        #expect(await refused.keyboard([]) { false }.value == .unanswered)
        #expect(await refused.element(.zero, []) { false }.value == .unanswered)
        #expect(asked.all.count == count)
    }

    // MARK: The real process

    /// Records the thread AppKit answers a question about the app on.
    private final class Answers: Sendable {
        static let shared = Answers()
        let threads = Mutex<[Bool]>([])
    }

    /// Runs `body` while AppKit's answer about the app's focused window records its thread,
    /// and returns the threads recorded: whether each was the main thread.
    private static func recordingAnswers(_ body: () async -> Void) async throws -> [Bool] {
        let first = try #require(class_getInstanceMethod(NSApplication.self, #selector(NSApplication.accessibilityFocusedWindow)))
        let second = try #require(class_getInstanceMethod(NSApplication.self, #selector(NSApplication.recorded_accessibilityFocusedWindow)))
        Answers.shared.threads.withLock { $0 = [] }
        method_exchangeImplementations(first, second)
        defer { method_exchangeImplementations(first, second) }
        await body()
        return Answers.shared.threads.withLock { $0 }
    }

    /// The real accessibility process asks this process for its focused window, and AppKit
    /// answers on the main thread: the question arrives as a message from another process.
    /// It needs the Accessibility permission for the app that hosts the tests, and asks
    /// nothing of any other app.
    @Test(.timeLimit(.minutes(1)), .liveSystem) func aQuestionAboutTheAppIsAnsweredOnTheMainThread() async throws {
        let launch = try #require(AccessibilityReader.Launch.real)
        let reader = AccessibilityReader(launch: launch, clock: TestAccessibilityClock().clock) { true }
        guard await reader.isPermitted() else {
            // Nothing was asked of any app: the process answers only whether it may ask.
            Issue.record("The accessibility process may not use the Accessibility API for the app that hosts the tests, so nothing was asked.")
            return
        }
        // The main thread is free to answer while this waits off it.
        let threads = try await Self.recordingAnswers {
            _ = await reader.focusedWindow(of: ProcessInfo.processInfo.processIdentifier)
        }
        #expect(!threads.isEmpty, "AppKit was not asked")
        #expect(threads.allSatisfy { $0 })
    }

    /// What the accessibility process is for: the same question asked inside this process
    /// from another thread is answered by AppKit on that thread, with no message sent. Run it
    /// alone; it makes AppKit answer off the main thread once, as the app must never do.
    @Test(.timeLimit(.minutes(1)), .liveSystem) func theSameQuestionAskedInsideTheAppIsAnsweredOnTheAskingThread() async throws {
        guard AXIsProcessTrusted() else {
            Issue.record("The app that hosts the tests may not use the Accessibility API, so nothing was asked.")
            return
        }
        let threads = try await Self.recordingAnswers {
            await withCheckedContinuation { continuation in
                startThread {
                    var window: AnyObject?
                    _ = AXUIElementCopyAttributeValue(AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier), kAXFocusedWindowAttribute as CFString, &window)
                    continuation.resume()
                }
            }
        }
        #expect(threads == [false])
    }
}

private extension NSApplication {
    /// Not the main actor's: the test of a request made inside the app has AppKit call it off the main thread.
    @objc nonisolated func recorded_accessibilityFocusedWindow() -> Any? {
        AccessibilityBoundaryTests.note(isMainThread: Thread.isMainThread)
        return nil
    }
}

extension AccessibilityBoundaryTests {
    fileprivate static func note(isMainThread: Bool) {
        Answers.shared.threads.withLock { $0.append(isMainThread) }
    }
}

/// Starts a thread at the quality of service of the tests that wait for it.
private func startThread(_ work: @escaping @Sendable () -> Void) {
    let thread = Thread(block: work)
    thread.qualityOfService = .userInitiated
    thread.start()
}
