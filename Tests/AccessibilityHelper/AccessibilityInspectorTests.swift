import ApplicationServices
import Foundation
import Synchronization
import Testing

/// What the accessibility process tells of single elements, with elements of the test's own.
struct AccessibilityInspectorTests {
    /// An element of a test: the process it belongs to and what it answers.
    private struct Element: Sendable {
        var process: pid_t?
        var texts: [String: String] = [:]
        var window: String?
        /// The attributes that the element fails to answer about.
        var failing: Set<String> = []
    }

    private struct Elements: AccessibilityElements {
        var atPoint: Element?
        var focused: Element?
        /// Whether the request for the element that has the keyboard fails.
        var failsFocus = false
        /// How long that request takes.
        var focusTime: TimeInterval = 0
        /// The processes that receive the keys, one for each time it is asked; the last stays.
        var typing: [pid_t] = []
        let typingReads = Counter()
        /// What each process says itself has the keyboard in it.
        var focusedIn: [pid_t: Element] = [:]
        /// How many times a process was asked that.
        let processesAsked = Counter()
        /// How many times an element was asked for a text.
        let reads = Counter()
        /// The apps of the processes that are running apps.
        var applications: [pid_t: String] = [:]
        /// Whether the list of running apps can be asked.
        var hasList = true
        /// How many times the app of a process was asked for.
        let lookups = Counter()

        func element(at point: CGPoint) -> Element? { atPoint }
        func focusedElement() -> AccessibilityRead<Element> {
            if focusTime > 0 { Thread.sleep(forTimeInterval: focusTime) }
            return failsFocus ? .unknown(error: -25204) : focused.map { .value($0) } ?? .none
        }
        func typingProcess() -> pid_t? {
            let read = typingReads.count.add(1, ordering: .relaxed).oldValue
            return typing.isEmpty ? nil : typing[min(read, typing.count - 1)]
        }
        func focusedElement(ofProcess process: pid_t) -> AccessibilityRead<Element> {
            processesAsked.count.add(1, ordering: .relaxed)
            return focusedIn[process].map { .value($0) } ?? .none
        }
        func process(of element: Element) -> pid_t? { element.process }
        func application(of process: pid_t) -> AccessibilityApplication {
            lookups.count.add(1, ordering: .relaxed)
            guard hasList else { return .unknown }
            return applications[process].map { .app(bundleID: "com.example.\($0.lowercased())", name: $0) } ?? .noApp
        }
        func read(_ attribute: String, of element: Element) -> AccessibilityRead<String> {
            reads.count.add(1, ordering: .relaxed)
            if element.failing.contains(attribute) { return .unknown(error: -25200) }
            return element.texts[attribute].map { .value($0) } ?? .none
        }
        func window(of element: Element) -> Element? { element.window.map { Element(process: element.process, texts: [kAXTitleAttribute: $0]) } }
    }

    private final class Counter: Sendable {
        let count = Atomic(0)
    }

    private static let owner: pid_t = 1

    private func inspector(atPoint: Element? = nil, focused: Element? = nil) -> AccessibilityInspector<Elements> {
        AccessibilityInspector(elements: Elements(atPoint: atPoint, focused: focused), owner: Self.owner)
    }

    @Test func whatIsAtAPointIsToldWithItsProcessAndWindow() {
        let long = String(repeating: "a", count: 300)
        let button = Element(
            process: 10, texts: [kAXRoleAttribute: "AXButton", kAXSubroleAttribute: "", kAXTitleAttribute: long, kAXDescriptionAttribute: "described", kAXIdentifierAttribute: "send"],
            window: "Message"
        )
        // What an element says is cut at 200 characters, and an empty text is none.
        #expect(inspector(atPoint: button).element(at: .zero) == .element(AccessibilityElement(
            process: 10, role: "AXButton", subrole: nil, title: String(repeating: "a", count: 200), identifier: "send", window: "Message"
        )))
        // An element without a title is named by its description. One whose process the
        // system does not tell, and that names no window, is told all the same.
        let image = Element(process: nil, texts: [kAXRoleAttribute: "AXImage", kAXDescriptionAttribute: "described"])
        #expect(inspector(atPoint: image).element(at: .zero) == .element(AccessibilityElement(process: nil, role: "AXImage", title: "described")))
        // Of an element of the app itself nothing is read: no record names the recorder.
        let own = inspector(atPoint: Element(process: Self.owner, texts: [kAXRoleAttribute: "AXMenuBarItem"]))
        #expect(own.element(at: .zero) == .excluded && own.elements.reads.count.load(ordering: .relaxed) == 0)
        // Where nothing is found, or the request fails, nothing is known of the place.
        #expect(inspector().element(at: .zero) == .elementUnknown)
    }

    /// The window server itself is asked here, since elements of a test's own cannot tell
    /// whether its answer is read rightly. For a moment it may name no process.
    @Test func theProcessThatReceivesTheKeysIsARunningOne() async throws {
        var process = TypingProcess.current
        for _ in 0..<50 where process == nil {
            try await Task.sleep(for: .milliseconds(100))
            process = TypingProcess.current
        }
        let found = try #require(process)
        // A process of another user may not be signalled, but it is there.
        #expect(kill(found, 0) == 0 || errno == EPERM)
    }

    @Test func whatHasTheKeyboardIsToldWithItsSubrole() {
        let field = Element(process: 10, texts: [kAXRoleAttribute: "AXTextArea", kAXSelectedTextAttribute: "chosen"])
        // Without the question for it, neither the selection nor the role is read.
        #expect(inspector(focused: field).focus(readsSelection: false) == .focus(AccessibilityFocus(process: 10)))
        #expect(inspector(focused: field).focus(readsSelection: true) == .focus(AccessibilityFocus(process: 10, role: "AXTextArea", selection: "chosen")))
        let password = Element(process: 10, texts: [kAXRoleAttribute: "AXTextField", kAXSubroleAttribute: kAXSecureTextFieldSubrole, kAXSelectedTextAttribute: "hunter2"])
        let secure = AccessibilityFocus(process: 10, subrole: AccessibilityFocus.secureTextFieldSubrole)
        #expect(inspector(focused: password).focus(readsSelection: true) == .focus(secure))
        #expect(secure.isPasswordField && !AccessibilityFocus(process: 10).isPasswordField)
        #expect(inspector().focus(readsSelection: true) == .focus(nil))
    }

    /// The app of an element is named in the reading of the element, by its process, so
    /// the answer is complete: for what is at a point with the app's name, for what has
    /// the keyboard once for all who ask, with the same two things. A process that is no
    /// running app is said to be none, and a list that cannot be asked is said to be not
    /// known, which is not the same. The app of an excluded process, or of no process, is
    /// not asked for.
    @Test func theAppOfAnElementIsNamedInItsReading() {
        let element = Element(process: 10, texts: [kAXRoleAttribute: "AXButton"])
        var asked = inspector(atPoint: element, focused: element)
        asked.elements.applications = [10: "Editor"]
        let editor = AccessibilityApplication.app(bundleID: "com.example.editor", name: "Editor")
        #expect(asked.element(at: .zero) == .element(AccessibilityElement(process: 10, application: editor, role: "AXButton")))
        #expect(asked.focus(readsSelection: true) == .focus(AccessibilityFocus(process: 10, application: editor, role: "AXButton")))
        #expect(asked.elements.lookups.count.load(ordering: .relaxed) == 2)
        #expect(asked.keyboard(excluding: [[], [11], [10]]) == [
            .focus(AccessibilityFocus(process: 10, application: editor)), .focus(AccessibilityFocus(process: 10, application: editor)), .excluded,
        ])
        #expect(asked.elements.lookups.count.load(ordering: .relaxed) == 3)
        #expect(asked.element(at: .zero, excluding: [10]) == .excluded && asked.focus(readsSelection: false, excluding: [10]) == .excluded)
        #expect(asked.elements.lookups.count.load(ordering: .relaxed) == 3)
        // A process that is no running app, and an element of no process.
        asked.elements.applications = [:]
        #expect(asked.element(at: .zero) == .element(AccessibilityElement(process: 10, application: .noApp, role: "AXButton")))
        asked.elements.hasList = false
        #expect(asked.element(at: .zero) == .element(AccessibilityElement(process: 10, application: .unknown, role: "AXButton")))
        #expect(asked.focus(readsSelection: false) == .focus(AccessibilityFocus(process: 10, application: .unknown)))
        let unknown = inspector(atPoint: Element(process: nil, texts: [kAXRoleAttribute: "AXImage"]))
        #expect(unknown.element(at: .zero) == .element(AccessibilityElement(process: nil, role: "AXImage")))
        #expect(unknown.elements.lookups.count.load(ordering: .relaxed) == 0)
    }

    /// One reading of who has the keyboard answers several askers, each for the processes
    /// it reads nothing of. Nothing more is read of an element that all of them leave out.
    @Test func oneReadingOfTheKeyboardAnswersEachAsker() {
        let field = Element(process: 10, texts: [kAXSubroleAttribute: "AXSecureTextField"])
        let asked = inspector(focused: field)
        #expect(asked.keyboard(excluding: [[], [10], [11]]) == [
            .focus(AccessibilityFocus(process: 10, subrole: "AXSecureTextField")), .excluded, .focus(AccessibilityFocus(process: 10, subrole: "AXSecureTextField")),
        ])
        #expect(asked.elements.reads.count.load(ordering: .relaxed) == 1)
        #expect(asked.keyboard(excluding: [[10], [10, 11]]) == [.excluded, .excluded])
        #expect(asked.elements.reads.count.load(ordering: .relaxed) == 1)
        #expect(inspector().keyboard(excluding: [[], [10]]) == [.focus(nil), .focus(nil)])
    }

    /// The selection of a password field and of the app itself never leaves its process.
    @Test func noSelectionIsReadOfTheAppItself() {
        let own = Element(process: Self.owner, texts: [kAXRoleAttribute: "AXTextArea", kAXSelectedTextAttribute: "chosen"])
        #expect(inspector(focused: own).focus(readsSelection: true) == .excluded)
        #expect(inspector(focused: own).focus(readsSelection: false) == .excluded)
        // An element whose process the system does not tell is read, as an element of no app.
        let unknown = Element(process: nil, texts: [kAXSelectedTextAttribute: "chosen"])
        #expect(inspector(focused: unknown).focus(readsSelection: true) == .focus(AccessibilityFocus(process: nil, selection: "chosen")))
    }

    /// Of an element of a process that the question names as excluded, nothing is read:
    /// not its name at a point, not what is selected in it.
    @Test func nothingIsReadOfAnExcludedProcess() {
        let button = Element(process: 10, texts: [kAXRoleAttribute: "AXButton", kAXTitleAttribute: "Private"], window: "Vault")
        let field = Element(process: 10, texts: [kAXRoleAttribute: "AXTextArea", kAXSelectedTextAttribute: "chosen"])
        let asked = inspector(atPoint: button, focused: field)
        #expect(asked.element(at: .zero, excluding: [10, 11]) == .excluded)
        #expect(asked.focus(readsSelection: true, excluding: [10]) == .excluded)
        #expect(asked.elements.reads.count.load(ordering: .relaxed) == 0)
        // Another process's exclusion changes nothing.
        #expect(asked.focus(readsSelection: true, excluding: [11]) == .focus(AccessibilityFocus(process: 10, role: "AXTextArea", selection: "chosen")))
        // An element whose process the system does not tell is of no excluded app.
        let unknown = Element(process: nil, texts: [kAXRoleAttribute: "AXImage"])
        #expect(inspector(atPoint: unknown).element(at: .zero, excluding: [10]) == .element(AccessibilityElement(process: nil, role: "AXImage")))
    }

    /// A request that failed tells nothing: not that no element has the keyboard, and not
    /// that the element is no password field. The answer says that it is not known, and
    /// no selection is read.
    @Test func aFailedRequestIsNotAnAnswerOfNoPasswordField() {
        var failing = inspector()
        failing.elements.failsFocus = true
        #expect(failing.focus(readsSelection: false) == .focusUnknown(failed: .element, error: -25204))
        let field = Element(process: 10, texts: [kAXRoleAttribute: "AXTextField", kAXSelectedTextAttribute: "hunter2"], failing: [kAXSubroleAttribute])
        #expect(inspector(focused: field).focus(readsSelection: false) == .focusUnknown(failed: .subrole, error: -25200))
        #expect(inspector(focused: field).focus(readsSelection: true) == .focusUnknown(failed: .subrole, error: -25200))
        // An element that says it has no subrole is no password field.
        #expect(inspector(focused: Element(process: 10)).focus(readsSelection: false) == .focus(AccessibilityFocus(process: 10)))
    }

    /// An inspector whose system-wide element fails to say who has the keyboard.
    private func failing(typing: [pid_t], focusedIn: [pid_t: Element], after time: TimeInterval = 0) -> AccessibilityInspector<Elements> {
        AccessibilityInspector(elements: Elements(failsFocus: true, focusTime: time, typing: typing, focusedIn: focusedIn), owner: Self.owner)
    }

    private static let failed = AccessibilityAnswer.focusUnknown(failed: .element, error: -25204)

    /// When the system-wide element fails, the app that receives the keys says it itself.
    @Test func theAppThatReceivesTheKeysIsAskedWhenTheSystemFails() {
        let field = Element(process: 10, texts: [kAXSubroleAttribute: "AXSearchField"])
        #expect(failing(typing: [10], focusedIn: [10: field]).focus(readsSelection: false) == .focus(AccessibilityFocus(process: 10, subrole: "AXSearchField")))
        // It is not asked when the system-wide element answers.
        var answered = failing(typing: [10], focusedIn: [10: field])
        answered.elements.failsFocus = false
        #expect(answered.focus(readsSelection: false) == .focus(nil))
        #expect(answered.elements.processesAsked.count.load(ordering: .relaxed) == 0)
        // Nor when the request failed because an app let the time run out.
        let slow = failing(typing: [10], focusedIn: [10: field], after: 0.06)
        #expect(slow.focus(readsSelection: false) == Self.failed)
        #expect(slow.elements.processesAsked.count.load(ordering: .relaxed) == 0)
        // The process that receives the keys is not told, or says that nothing has them.
        #expect(failing(typing: [], focusedIn: [10: field]).focus(readsSelection: false) == Self.failed)
        #expect(failing(typing: [10], focusedIn: [:]).focus(readsSelection: false) == Self.failed)
    }

    /// A password field is told as one in this way too, its selection is not read, and one
    /// that does not say what it is stays unknown.
    @Test func aPasswordFieldIsToldWhenItsAppIsAsked() {
        let password = Element(process: 10, texts: [kAXSubroleAttribute: "AXSecureTextField", kAXSelectedTextAttribute: "hunter2"])
        #expect(failing(typing: [10], focusedIn: [10: password]).focus(readsSelection: true) == .focus(AccessibilityFocus(process: 10, subrole: "AXSecureTextField")))
        let silent = Element(process: 10, failing: [kAXSubroleAttribute])
        #expect(failing(typing: [10], focusedIn: [10: silent]).focus(readsSelection: false) == .focusUnknown(failed: .subrole, error: -25200))
    }

    /// An excluded app that receives the keys is not asked, and this app never is. An
    /// element of an excluded app is left out whichever process named it.
    @Test func anExcludedAppIsNotAskedWhoHasTheKeyboard() {
        let field = Element(process: 10, texts: [kAXSelectedTextAttribute: "chosen"])
        let excluded = failing(typing: [10], focusedIn: [10: field])
        #expect(excluded.focus(readsSelection: true, excluding: [10]) == .excluded)
        #expect(excluded.elements.processesAsked.count.load(ordering: .relaxed) == 0)
        let own = failing(typing: [Self.owner], focusedIn: [Self.owner: Element(process: Self.owner)])
        #expect(own.focus(readsSelection: true) == .excluded)
        #expect(own.elements.processesAsked.count.load(ordering: .relaxed) == 0)
        // Each asker leaves out its own, also when the app names no element.
        #expect(failing(typing: [10], focusedIn: [10: field]).keyboard(excluding: [[], [10]]) == [.focus(AccessibilityFocus(process: 10)), .excluded])
        #expect(failing(typing: [10], focusedIn: [:]).keyboard(excluding: [[], [10]]) == [Self.failed, .excluded])
        // The process that receives the keys and the one of its element differ.
        let within = failing(typing: [10], focusedIn: [10: Element(process: 11)])
        #expect(within.keyboard(excluding: [[10], [11], [12]]) == [.excluded, .excluded, .focus(AccessibilityFocus(process: 11))])
        #expect(within.elements.reads.count.load(ordering: .relaxed) == 1)
    }

    /// When another app receives the keys by the time the answer comes, nothing is known.
    @Test func aChangeOfTheAppThatReceivesTheKeysTellsNothing() {
        let field = Element(process: 10), other = Element(process: 11)
        let changed = failing(typing: [10, 11], focusedIn: [10: field, 11: other])
        #expect(changed.focus(readsSelection: true) == Self.failed)
        #expect(changed.elements.reads.count.load(ordering: .relaxed) == 0)
        #expect(changed.elements.processesAsked.count.load(ordering: .relaxed) == 1)
    }

    @Test func aLongSelectionIsCut() throws {
        let long = String(repeating: "a", count: AccessibilityFocus.maximumSelectionLength + 1)
        guard case .focus(let focus?) = inspector(focused: Element(process: 10, texts: [kAXSelectedTextAttribute: long])).focus(readsSelection: true) else {
            Issue.record("No element was told.")
            return
        }
        #expect(focus.selection?.count == AccessibilityFocus.maximumSelectionLength && focus.isSelectionCut)
        // Characters of many code units each are cut by the units, which a message's length goes by.
        let family = "\u{1F468}\u{200D}\u{1F469}\u{200D}\u{1F467}\u{200D}\u{1F466}"
        let wide = String(repeating: family, count: AccessibilityFocus.maximumSelectionUnits / family.utf16.count + 10)
        guard case .focus(let cut?) = inspector(focused: Element(process: 10, texts: [kAXSelectedTextAttribute: wide])).focus(readsSelection: true) else {
            Issue.record("No element was told.")
            return
        }
        let units = try #require(cut.selection?.utf16.count)
        #expect(units <= AccessibilityFocus.maximumSelectionUnits && units > AccessibilityFocus.maximumSelectionUnits - family.utf16.count && cut.isSelectionCut)
        #expect(cut.selection?.last == Character(family))
    }
}
