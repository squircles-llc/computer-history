import ApplicationServices

/// Answers the questions about single elements: what is at a point, and what has the
/// keyboard. It tells what it finds; what is recorded of it is decided by the app.
struct AccessibilityInspector<Elements: AccessibilityElements>: Sendable {
    /// What an element says about itself is cut at this length.
    static var maximumLength: Int { 200 }

    let elements: Elements
    /// The app this process works for.
    let owner: pid_t

    /// - Parameter excluded: The processes of which nothing is read.
    func element(at point: CGPoint, excluding excluded: Set<pid_t> = []) -> AccessibilityAnswer {
        guard let found = elements.element(at: point) else { return .element(nil) }
        let process = elements.process(of: found)
        if let process, excluded.contains(process) { return .excluded }
        return .element(AccessibilityElement(
            process: process, role: text(kAXRoleAttribute, of: found), subrole: text(kAXSubroleAttribute, of: found),
            // What a password field shows is its dots; its name is enough.
            title: text(kAXTitleAttribute, of: found) ?? text(kAXDescriptionAttribute, of: found),
            identifier: text(kAXIdentifierAttribute, of: found),
            window: elements.window(of: found).flatMap { text(kAXTitleAttribute, of: $0) }
        ))
    }

    /// - Parameter excluded: The processes of which nothing is read.
    func focus(readsSelection: Bool, excluding excluded: Set<pid_t> = []) -> AccessibilityAnswer {
        guard let found = elements.focusedElement() else { return .focus(nil) }
        let process = elements.process(of: found)
        if let process, excluded.contains(process) { return .excluded }
        var focus = AccessibilityFocus(process: process, subrole: text(kAXSubroleAttribute, of: found))
        // What is selected in the app itself is not read, nor in a password field.
        guard readsSelection, process != owner, !focus.isPasswordField else { return .focus(focus) }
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

    private func text(_ attribute: String, of element: Elements.Element) -> String? {
        elements.text(attribute, of: element).flatMap { $0.isEmpty ? nil : String($0.prefix(Self.maximumLength)) }
    }
}
