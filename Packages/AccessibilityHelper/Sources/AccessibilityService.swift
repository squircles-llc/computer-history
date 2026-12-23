import ApplicationServices
import Foundation
import OSLog
import Synchronization

/// The accessibility process: a tool inside the app that makes every request of the
/// Accessibility API that the app needs, and is not the app.
///
/// A request of the Accessibility API can come back to the process that makes it: the
/// system passes a question about a point or about the keyboard to whichever app is
/// concerned, and a question asked of one app to the process that draws a view in that
/// app's window. When that process is the asking one, the API answers inside it, in
/// AppKit, on the asking thread, and AppKit's accessibility is the main thread's alone. This
/// process has no interface for a request to come back to, so a question about the app
/// reaches the app as any other process's does: as a message, answered on its main thread.
///
/// It reads questions from its standard input and writes the answers to its standard output
/// (`AccessibilityChannel`), several at a time, and ends at once when the app closes the
/// pipe or is gone, also while an app keeps it waiting. It asks nothing while it may not use
/// the Accessibility API; the system decides that by the app that started it.
enum AccessibilityService {
    /// How many questions the process works on at a time: of those that read many elements
    /// (`AccessibilityQuestion.isLong`), and of the others. A question beyond that is
    /// answered at once as not taken, so that nothing waits unseen.
    ///
    /// The questions about who has the keyboard are not among them
    /// (`AccessibilityQuestion.keyboardExclusion`). There is one for every key, and one
    /// that is not taken is a key that is not recorded, so none is refused. A reading is
    /// begun for a question as soon as it comes, whatever other readings are being made
    /// and whatever answers are being written: an answer tells who had the keyboard when
    /// its question came, not after an app was slow to answer the one before. Only the
    /// questions that come before a reading that was begun for the first of them has
    /// started share that reading. The app that asks limits how many wait.
    struct Limits: Sendable {
        var long = 2
        var short = 8
    }

    /// Runs the accessibility process: answers the app's questions until the app is gone.
    static func run() -> Never {
        let logger = Logger(subsystem: "Accessibility", category: "AccessibilityService")
        let owner = getppid()
        // The end of the app ends this process, whatever its threads wait for.
        let watch = DispatchSource.makeProcessSource(identifier: owner, eventMask: .exit, queue: .global(qos: .userInitiated))
        watch.setEventHandler { exit(0) }
        watch.resume()
        // An app that ended before the watch was set leaves this process to the system's first process.
        guard getppid() == owner, owner > 1 else { exit(0) }
        let isTrusted = AXIsProcessTrusted()
        logger.notice("The accessibility process started for the app \(owner, privacy: .public). The system trusts it to use the Accessibility API: \(isTrusted ? "yes" : "no", privacy: .public).")
        AccessibilityMessaging.prepare()
        let inspector = AccessibilityInspector(elements: AccessibilityAPI(), owner: owner)
        // The watch is kept for as long as questions are answered: a source that nothing
        // keeps is let go of, and never fires.
        withExtendedLifetime(watch) {
            serve(
                input: STDIN_FILENO, output: STDOUT_FILENO, limits: Limits(), isAllowed: { AXIsProcessTrusted() },
                keyboard: { inspector.keyboard(excluding: $0.map(Set.init)) }
            ) { answer($0, inspector: inspector) }
        }
        exit(0)
    }

    /// Answers the questions read from `input` on `output`, several at a time, and returns
    /// when `input` ends or `output` takes no more. It does not wait for the questions it
    /// still works on: nobody reads their answers.
    /// - Parameters:
    ///   - isAllowed: Whether the system lets the process use the Accessibility API now.
    ///     While it does not, every question is refused and nothing is asked of any app.
    ///   - keyboard: Reads once who has the keyboard and answers each of the questions
    ///     about it that wait together, which are given by the processes they name.
    ///   - answer: Answers one question of any other kind.
    static func serve(
        input: Int32, output: Int32, limits: Limits, isAllowed: @escaping @Sendable () -> Bool,
        keyboard: @escaping @Sendable ([[pid_t]]) -> [AccessibilityAnswer],
        answer: @escaping @Sendable (AccessibilityQuestion) -> AccessibilityAnswer
    ) {
        // Writing to an app that is gone ends the write, not the process by a signal.
        _ = fcntl(output, F_SETNOSIGPIPE, 1)
        let state = Mutex((isOpen: true, long: 0, short: 0))
        // The questions about the keyboard for which a reading was begun and has not started.
        let keys = Mutex([(number: UInt64, excluded: [pid_t])]())
        let writing = Mutex(())
        // What asks waits for the answer at this quality of service.
        let work = DispatchQueue(label: "AccessibilityService", qos: .userInitiated, attributes: .concurrent)
        @Sendable func write(_ reply: AccessibilityChannel.Reply) {
            let sent = writing.withLock { _ in AccessibilityChannel.write(reply, to: output) }
            switch sent {
            case .sent: break
            // An answer that cannot be sent is told as that, to the one question.
            case .tooLong: write(AccessibilityChannel.Reply(number: reply.number, outcome: .tooLong))
            case .failed: state.withLock { $0.isOpen = false }
            }
        }
        @Sendable func readKeyboard() {
            let asked = keys.withLock { keys in
                defer { keys = [] }
                return keys
            }
            let answers = isAllowed() ? keyboard(asked.map(\.excluded)) : []
            for (index, question) in asked.enumerated() {
                write(AccessibilityChannel.Reply(number: question.number, outcome: index < answers.count ? .answer(answers[index]) : .refused))
            }
        }
        while let request = AccessibilityChannel.read(AccessibilityChannel.Request.self, from: input), state.withLock({ $0.isOpen }) {
            if let excluded = request.question.keyboardExclusion {
                let begins = keys.withLock { keys in
                    keys.append((request.number, excluded))
                    return keys.count == 1
                }
                if begins { work.async { readKeyboard() } }
                continue
            }
            let isLong = request.question.isLong
            let isTaken = state.withLock { state in
                if isLong {
                    guard state.long < limits.long else { return false }
                    state.long += 1
                } else {
                    guard state.short < limits.short else { return false }
                    state.short += 1
                }
                return true
            }
            guard isTaken else {
                write(AccessibilityChannel.Reply(number: request.number, outcome: .busy))
                continue
            }
            work.async {
                let outcome: AccessibilityOutcome = isAllowed() ? .answer(answer(request.question)) : .refused
                // The place is free before the answer is read, so the next question finds it.
                state.withLock { state in
                    if isLong { state.long -= 1 } else { state.short -= 1 }
                }
                write(AccessibilityChannel.Reply(number: request.number, outcome: outcome))
            }
        }
    }

    private static func answer(_ question: AccessibilityQuestion, inspector: AccessibilityInspector<AccessibilityAPI>) -> AccessibilityAnswer {
        switch question {
        case .permission:
            return .permitted
        case .element(let x, let y, let excluded):
            return inspector.element(at: CGPoint(x: x, y: y), excluding: Set(excluded))
        case .focus(let readsSelection, let excluded):
            return inspector.focus(readsSelection: readsSelection, excluding: Set(excluded))
        case .focusedWindow(let process):
            let tree = AccessibilityTree()
            return .focusedWindow(tree.focusedWindow(ofProcess: process).map { element in
                var window = tree.window(element)
                if window.document == nil { window.page = page(in: element, title: window.title, observation: nil) }
                return window
            })
        case .windowContent(let process, let asksForTree):
            let tree = asksForTree ? askForTree(process) : nil
            let reader = AccessibilityTree()
            return .windowContent(reader.focusedWindow(ofProcess: process).map { WindowContentReader.read(from: $0, in: reader) }, tree: tree)
        case .windowDocument(let process, let observation):
            let content = document(ofFocusedWindowOf: process, observation: observation)
            return .windowDocument(url: content.url, document: content.document)
        case .notifications(let process):
            return .notifications(notifications(of: process))
        case .press(let process, let button):
            return .pressed(press(button, of: process))
        }
    }

    /// Apps made with Electron do not build the accessibility tree of their content until
    /// an assistive app asks for it with this attribute. Other apps do not have the
    /// attribute and refuse it.
    private static func askForTree(_ process: pid_t) -> TreeRequest {
        switch AXUIElementSetAttributeValue(AXUIElementCreateApplication(process), "AXManualAccessibility" as CFString, kCFBooleanTrue) {
        case .success: .taken
        case .cannotComplete: .unanswered
        default: .unknown
        }
    }
}
