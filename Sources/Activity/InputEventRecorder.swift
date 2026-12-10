import AppKit
import ApplicationServices
import Carbon
import Foundation

/// Turns the user's input into events of the activity log: clicks and drags with what
/// was under the pointer, key presses that are commands, what was typed, and what was
/// copied.
///
/// Typed characters are gathered and written as one event when typing stops for a few
/// seconds or the user does something else. Nothing is gathered while the system's
/// secure input is on or a password field has the keyboard, and text that looks like a
/// secret is replaced before it is stored.
actor InputEventRecorder {
    static let clickKind = "click"
    static let dragKind = "drag"
    static let keyPressKind = "keyPress"
    static let typedTextKind = "typedText"
    static let clipboardKind = "clipboardChanged"

    /// Typing that stops for this long is written.
    private let typingPause: Duration
    /// A press that moves at least this far before the release is a drag.
    private static let dragDistance: CGFloat = 8
    /// Copied text beyond this length is cut; the event says so.
    private static let maximumClipboardLength = 20_000

    private struct Element: Encodable {
        var role: String?
        var subrole: String?
        var title: String?
        var identifier: String?
        /// The app the element belongs to, by its identifier beside its name.
        var bundleID: String?
        var applicationName: String?
        /// The title of the window the element is in.
        var window: String?
    }

    private struct ClickValue: Encodable {
        let button: InputEvent.MouseButton
        let clickCount: Int
        let modifiers: [InputEvent.Modifier]?
        let x: Double
        let y: Double
        let target: Element?
    }

    private struct DragValue: Encodable {
        let button: InputEvent.MouseButton
        let fromX: Double
        let fromY: Double
        let toX: Double
        let toY: Double
    }

    /// A key pressed: the key and the modifiers by their identifiers, and how the system's
    /// menus would show them.
    private struct KeyPressValue: Encodable {
        let keys: String
        let keyCode: UInt16
        let modifiers: [InputEvent.Modifier]?
    }

    private struct TypedTextValue: Encodable {
        let text: String
        /// How many characters from before this typing were deleted with the delete key.
        let deletedBefore: Int?
        let duration: Double
    }

    private struct ClipboardValue: Encodable {
        let types: [String]
        let text: String?
        let isTruncated: Bool?
        /// The files copied, each by its path beside its name.
        let files: [File]?

        struct File: Encodable {
            let path: String
            let name: String
        }
    }

    private struct Typing {
        var text = ""
        var deletedBefore = 0
        let start: Date
        var last: Date
        let bundleID: String?
    }

    private let log: ActivityRecorder
    /// Reports the app in front, which an event belongs to.
    private let frontBundleID: @Sendable () async -> String?
    /// Stands in for asking the system whether what is typed now is a secret, in tests.
    private let isSecureEntry: (@Sendable () -> Bool)?
    private var recordsTypedText = true
    private var recordsClipboard = true
    private var typing: Typing?
    private var typingTimeout: Task<Void, Never>?
    private var press: (button: InputEvent.MouseButton, location: CGPoint)?
    private let systemWide = AXUIElementCreateSystemWide()

    init(
        log: ActivityRecorder, isSecureEntry: (@Sendable () -> Bool)? = nil, typingPause: Duration = .seconds(3),
        frontBundleID: @escaping @Sendable () async -> String?
    ) {
        self.log = log
        self.typingPause = typingPause
        self.isSecureEntry = isSecureEntry
        self.frontBundleID = frontBundleID
        // Another app that is slow to answer must not hold up the events behind this one.
        AccessibilityMessaging.prepare()
    }

    func configure(recordsTypedText: Bool, recordsClipboard: Bool) {
        self.recordsTypedText = recordsTypedText
        self.recordsClipboard = recordsClipboard
        if !recordsTypedText { typing = nil }
    }

    func handle(_ event: InputEvent, at date: Date) async {
        switch event {
        case .mouseDown(let button, let location, let clickCount, let modifiers):
            await finishTyping()
            press = (button, location)
            let target = element(at: location)
            // A click belongs to the app it lands in, which is not yet in front when the
            // click brings it forward.
            let bundleID = if let bundleID = target?.bundleID { bundleID } else { await frontBundleID() }
            log.record(
                event: Self.clickKind, identifier: nil,
                value: ClickValue(
                    button: button, clickCount: clickCount, modifiers: modifiers.isEmpty ? nil : modifiers,
                    x: location.x, y: location.y, target: target
                ),
                bundleID: bundleID, at: date
            )
        case .mouseUp(let button, let location):
            guard let press, press.button == button else { return }
            self.press = nil
            guard hypot(location.x - press.location.x, location.y - press.location.y) >= Self.dragDistance else { return }
            log.record(
                event: Self.dragKind, identifier: nil,
                value: DragValue(button: button, fromX: press.location.x, fromY: press.location.y, toX: location.x, toY: location.y),
                bundleID: await frontBundleID(), at: date
            )
        case .keyDown(let characters, let name, let keyCode, let modifiers, let isRepeat):
            await keyDown(characters: characters, name: name, keyCode: keyCode, modifiers: modifiers, isRepeat: isRepeat, at: date)
        case .clipboard(let types, let text, let files):
            guard recordsClipboard else { return }
            let redacted = text.map(SecretRedactor.redact)
            let isTruncated = (redacted?.count ?? 0) > Self.maximumClipboardLength
            log.record(
                event: Self.clipboardKind, identifier: nil,
                value: ClipboardValue(
                    types: types, text: redacted.map { String($0.prefix(Self.maximumClipboardLength)) }, isTruncated: isTruncated ? true : nil,
                    files: files.isEmpty ? nil : files.map { ClipboardValue.File(path: $0.path(percentEncoded: false), name: $0.lastPathComponent) }
                ),
                bundleID: await frontBundleID(), at: date
            )
        }
    }

    /// Writes what was typed so far, as when the app in front changes.
    func finishTyping() async {
        typingTimeout?.cancel()
        typingTimeout = nil
        guard let typing else { return }
        self.typing = nil
        guard !typing.text.isEmpty || typing.deletedBefore > 0 else { return }
        log.record(
            event: Self.typedTextKind, identifier: nil,
            value: TypedTextValue(
                text: SecretRedactor.redact(typing.text), deletedBefore: typing.deletedBefore > 0 ? typing.deletedBefore : nil,
                duration: typing.last.timeIntervalSince(typing.start)
            ),
            bundleID: typing.bundleID, at: typing.start
        )
    }

    private func keyDown(
        characters: String, name: String, keyCode: UInt16, modifiers: [InputEvent.Modifier], isRepeat: Bool, at date: Date
    ) async {
        let scalar = characters.unicodeScalars.first
        let isDelete = keyCode == UInt16(kVK_Delete)
        // Keys that do something rather than type: with Command or Control held, and
        // Return, Tab and Escape.
        let isCommand = modifiers.contains(.command) || modifiers.contains(.control)
        if isCommand || [kVK_Return, kVK_ANSI_KeypadEnter, kVK_Tab, kVK_Escape].contains(Int(keyCode)) {
            await finishTyping()
            guard !isRepeat else { return }
            log.record(
                event: Self.keyPressKind, identifier: nil,
                value: KeyPressValue(
                    keys: InputEvent.Modifier.symbols(modifiers) + InputEvent.keyName(keyCode: keyCode, character: name),
                    keyCode: keyCode, modifiers: modifiers.isEmpty ? nil : modifiers
                ),
                bundleID: await frontBundleID(), at: date
            )
            return
        }
        // Arrows and function keys move about; what is typed after them is elsewhere.
        let isFunctionKey = scalar.map { (0xF700...0xF8FF).contains($0.value) } ?? false
        if isFunctionKey {
            await finishTyping()
            return
        }
        guard recordsTypedText, isDelete || scalar.map({ $0.value >= 0x20 && $0.value != 0x7F }) == true else { return }
        if typing == nil {
            guard !(isSecureEntry?() ?? (IsSecureEventInputEnabled() || isPasswordFieldFocused())) else { return }
            typing = Typing(start: date, last: date, bundleID: await frontBundleID())
        }
        if isDelete {
            if typing?.text.isEmpty == true { typing?.deletedBefore += 1 } else { typing?.text.removeLast() }
        } else {
            typing?.text += characters
        }
        typing?.last = date
        typingTimeout?.cancel()
        typingTimeout = Task { [weak self, typingPause] in
            try? await Task.sleep(for: typingPause)
            guard !Task.isCancelled else { return }
            await self?.finishTyping()
        }
    }

    // MARK: Accessibility

    private static func string(_ attribute: String, of element: AXUIElement) -> String? {
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return (value as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(200)) }
    }

    /// What is under a point of the screen, as far as the app there tells.
    private func element(at location: CGPoint) -> Element? {
        guard AXIsProcessTrusted() else { return nil }
        var found: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(location.x), Float(location.y), &found) == .success,
              let found else { return nil }
        let subrole = Self.string(kAXSubroleAttribute, of: found)
        var processIdentifier: pid_t = 0
        let application = AXUIElementGetPid(found, &processIdentifier) == .success
            ? NSRunningApplication(processIdentifier: processIdentifier) : nil
        var window: AnyObject?
        let windowTitle = AXUIElementCopyAttributeValue(found, kAXWindowAttribute as CFString, &window) == .success
            && window.map({ CFGetTypeID($0) == AXUIElementGetTypeID() }) == true
            ? Self.string(kAXTitleAttribute, of: window as! AXUIElement) : nil
        return Element(
            role: Self.string(kAXRoleAttribute, of: found), subrole: subrole,
            // What a password field shows is its dots; its name is enough.
            title: Self.string(kAXTitleAttribute, of: found) ?? Self.string(kAXDescriptionAttribute, of: found),
            identifier: Self.string(kAXIdentifierAttribute, of: found),
            bundleID: application?.bundleIdentifier, applicationName: application?.localizedName, window: windowTitle
        )
    }

    private func isPasswordFieldFocused() -> Bool {
        guard AXIsProcessTrusted() else { return false }
        var focused: AnyObject?
        guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let focused, CFGetTypeID(focused) == AXUIElementGetTypeID() else { return false }
        return Self.string(kAXSubroleAttribute, of: focused as! AXUIElement) == (kAXSecureTextFieldSubrole as String)
    }
}
