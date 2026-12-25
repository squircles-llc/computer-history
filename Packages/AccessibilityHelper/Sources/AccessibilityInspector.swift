import ApplicationServices

/// Answers the questions about single elements: what is at a point, and what has the
/// keyboard. It tells what it finds; what is recorded of it is decided by the app.
///
/// It names the app of the process an element belongs to, in the same reading. So the
/// time that takes is part of the time of the question it is read for, the answer
/// arrives complete, and the process is the one the element was read of.
struct AccessibilityInspector<Elements: AccessibilityElements>: Sendable {
    /// What an element says about itself is cut at this length.
    static var maximumLength: Int { 200 }
    /// A request that failed within this time failed without waiting for an app.
    static var quickFailure: Duration { .milliseconds(50) }

    var elements: Elements
    /// The app this process works for.
    let owner: pid_t

    /// - Parameter excluded: The processes of which nothing is read.
    func element(at point: CGPoint, excluding excluded: Set<pid_t> = []) -> AccessibilityAnswer {
        guard let found = elements.element(at: point) else { return .elementUnknown }
        let process = elements.process(of: found)
        if let process, process == owner || excluded.contains(process) { return .excluded }
        return .element(AccessibilityElement(
            process: process, application: process.map(elements.application) ?? .noApp, role: text(kAXRoleAttribute, of: found), subrole: text(kAXSubroleAttribute, of: found),
            // What a password field shows is its dots; its name is enough.
            title: text(kAXTitleAttribute, of: found) ?? text(kAXDescriptionAttribute, of: found),
            identifier: text(kAXIdentifierAttribute, of: found),
            window: elements.window(of: found).flatMap { text(kAXTitleAttribute, of: $0) }
        ))
    }

    /// - Parameter excluded: The processes of which nothing is read.
    func focus(readsSelection: Bool, excluding excluded: Set<pid_t> = []) -> AccessibilityAnswer {
        let (found, answers) = keyboard(excluding: [excluded])
        // What is selected in a password field is not read.
        guard readsSelection, let found, case .focus(var focus?) = answers[0], !focus.isPasswordField else { return answers[0] }
        focus.role = elements.text(kAXRoleAttribute, of: found)
        if let selection = elements.text(kAXSelectedTextAttribute, of: found) {
            let start = TextCut.start(
                of: selection, characters: AccessibilityFocus.maximumSelectionLength, units: AccessibilityFocus.maximumSelectionUnits
            )
            focus.selection = String(start.text)
            focus.isSelectionCut = start.isCut
        }
        return .focus(focus)
    }

    /// Who has the keyboard, read once and answered for each of the askers, which differ
    /// in the processes of which nothing is read.
    ///
    /// The system-wide element at times fails to say it, at once and for many seconds, while
    /// the app that has the keyboard answers. That app is then asked itself.
    func keyboard(excluding askers: [Set<pid_t>]) -> [AccessibilityAnswer] {
        keyboard(excluding: askers).answers
    }

    private func keyboard(excluding askers: [Set<pid_t>]) -> (element: Elements.Element?, answers: [AccessibilityAnswer]) {
        func all(_ answer: AccessibilityAnswer) -> [AccessibilityAnswer] { Array(repeating: answer, count: askers.count) }
        let found: Elements.Element
        /// The process that receives the keys, when it was asked itself.
        var asked: pid_t?
        let start = ContinuousClock.now
        switch elements.focusedElement() {
        case .value(let element): found = element
        case .none: return (nil, all(.focus(nil)))
        case .unknown(let error):
            let failed = AccessibilityAnswer.focusUnknown(failed: .element, error: error)
            // An app that let the time run out would do so again.
            guard ContinuousClock.now - start < Self.quickFailure, let process = elements.typingProcess() else { return (nil, all(failed)) }
            // Nothing is asked of a process that every asker leaves out.
            guard !askers.allSatisfy({ isExcluded(process, by: $0) }) else { return (nil, all(.excluded)) }
            // The process receives the keys, so an answer that no element has them tells
            // nothing; nor does one from a process that no longer receives them.
            guard case .value(let element) = elements.focusedElement(ofProcess: process), elements.typingProcess() == process else {
                return (nil, askers.map { isExcluded(process, by: $0) ? .excluded : failed })
            }
            found = element
            asked = process
        }
        let process = elements.process(of: found)
        let areExcluded = askers.map { isExcluded(process, by: $0) || isExcluded(asked, by: $0) }
        // Nothing more is read of an element that every asker leaves out.
        guard areExcluded.contains(false) else { return (found, all(.excluded)) }
        // The subrole tells a password field. A request for it that failed tells nothing.
        let known: AccessibilityAnswer
        switch elements.read(kAXSubroleAttribute, of: found) {
        case .value(let text): known = .focus(focus(of: process, subrole: text.isEmpty ? nil : String(text.prefix(Self.maximumLength))))
        case .none: known = .focus(focus(of: process, subrole: nil))
        case .unknown(let error): known = .focusUnknown(failed: .subrole, error: error)
        }
        return (found, areExcluded.map { $0 ? .excluded : known })
    }

    private func isExcluded(_ process: pid_t?, by excluded: Set<pid_t>) -> Bool {
        process.map { $0 == owner || excluded.contains($0) } ?? false
    }

    private func focus(of process: pid_t?, subrole: String?) -> AccessibilityFocus {
        AccessibilityFocus(process: process, application: process.map(elements.application) ?? .noApp, subrole: subrole)
    }

    private func text(_ attribute: String, of element: Elements.Element) -> String? {
        elements.text(attribute, of: element).flatMap { $0.isEmpty ? nil : String($0.prefix(Self.maximumLength)) }
    }
}
