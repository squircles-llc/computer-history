import Carbon
import Foundation

/// Turns the user's input into events of the activity log: clicks and drags with what
/// was under the pointer, key presses that are commands, what was typed, and what was
/// copied.
///
/// Typed characters are gathered and written as one event when typing stops for a few
/// seconds or the user does something else. Nothing is gathered while the system's
/// secure input is on or a password field has the keyboard, and text that looks like a
/// secret is replaced before it is stored. Nothing done in a private browser window, or in
/// one that may be, is recorded (`PrivateWindows`).
actor InputEventRecorder {
    static let clickKind = "click"
    static let dragKind = "drag"
    static let keyPressKind = "keyPress"
    static let typedTextKind = "typedText"
    static let clipboardKind = "clipboardChanged"

    /// Typing that stops for this long is written.
    private let typingPause: Duration
    private let clock: any Clock<Duration>
    /// A timeout, app activation or change of preferences cannot interrupt a handler
    /// while it waits for the app in front.
    private let work = OrderedTasks(priority: .userInitiated)
    /// A press that moves at least this far before the release is a drag.
    private static let dragDistance: CGFloat = 8
    /// Copied text beyond this length is cut; the event says so.
    private static let maximumClipboardLength = 20_000

    // Every value names the app the input went to, the same app the exclusion of apps
    // decides by, so that what is stored of an app is found by it alone.
    private struct ClickValue: Encodable {
        let bundleID: String?
        let button: InputEvent.MouseButton
        let clickCount: Int
        let modifiers: [InputEvent.Modifier]?
        let x: Double
        let y: Double
        let target: InputElement?
    }

    private struct DragValue: Encodable {
        let bundleID: String?
        let button: InputEvent.MouseButton
        let fromX: Double
        let fromY: Double
        let toX: Double
        let toY: Double
    }

    /// A key pressed: the key and the modifiers by their identifiers, and how the system's
    /// menus would show them.
    private struct KeyPressValue: Encodable {
        let bundleID: String?
        let keys: String
        let keyCode: UInt16
        let modifiers: [InputEvent.Modifier]?
    }

    private struct TypedTextValue: Encodable {
        let bundleID: String?
        let text: String
        /// How many characters from before this typing were deleted with the delete key.
        let deletedBefore: Int?
        let duration: Double
    }

    private struct ClipboardValue: Encodable {
        let bundleID: String?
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
        let received: RecordingConfiguration
        let start: Date
        var last: Date
        let bundleID: String?
    }

    private let log: ActivityRecorder
    private let context: InputContext
    private var timeoutNumber = 0
    private var typing: Typing?
    private var typingTimeout: Task<Void, Never>?
    /// The button held, where it was pressed, and the app the press went to, which a drag
    /// belongs to.
    private var press: (button: InputEvent.MouseButton, location: CGPoint, bundleID: String?)?

    /// - Parameter context: What is asked about the Mac when the user does something.
    init(log: ActivityRecorder, context: InputContext, clock: any Clock<Duration>, typingPause: Duration = .seconds(3)) {
        self.clock = clock
        self.log = log
        self.context = context
        self.typingPause = typingPause
    }

    /// When an event last found a private window in front or under the pointer.
    private var privateWindowSeen: Date?

    private func sawPrivateWindow(at date: Date) {
        privateWindowSeen = max(privateWindowSeen ?? date, date)
    }

    /// A keystroke received while typing is off must never wait for a handler
    /// that might see the switch on again.
    @discardableResult
    nonisolated func receive(_ event: InputEvent, at date: Date) -> Task<Void, Never>? {
        let received = log.configuration
        guard received.allows(event.recordingSwitch, since: received) else { return nil }
        return work.add { await self.handle(event, at: date, received: received) }
    }

    /// A change of exclusion ends a burst under its old app. A pause or a disabled
    /// source discards unfinished input, including any pending timeout.
    nonisolated func configure(_ choices: RecordingConfiguration) {
        work.add { await self.apply(choices) }
    }

    private func apply(_ choices: RecordingConfiguration) {
        if choices.isPaused || choices.turnedOff.contains(.typedText) {
            typing = nil
            finishBurst()
        } else if let typing, typing.received.excludedBundleIDs != choices.excludedBundleIDs {
            finishBurst()
        }
        if choices.isPaused || choices.excludedApps.isExcluded(press?.bundleID) { press = nil }
    }

    @discardableResult
    nonisolated func endTyping() -> Task<Void, Never> {
        work.add { await self.finishBurst() }
    }

    private func handle(_ event: InputEvent, at date: Date, received: RecordingConfiguration) async {
        let source = event.recordingSwitch
        guard log.configuration.allows(source, since: received) else { return }
        switch event {
        case .mouseDown(let button, let location, let clickCount, let modifiers):
            finishBurst()
            // A press in a private window starts no drag either.
            press = nil
            let target = context.element(location)
            // A click belongs to the app it lands in, which is not yet in front when the
            // click brings it forward.
            let bundleID: String?
            if let target, let targetBundleID = target.bundleID {
                guard !target.isInPrivateWindow else { return sawPrivateWindow(at: date) }
                bundleID = targetBundleID
            } else {
                let front = await context.front()
                guard log.configuration.allows(source, since: received) else { return }
                guard !front.isPrivateWindow else { return sawPrivateWindow(at: date) }
                bundleID = front.bundleID
            }
            guard log.configuration.allows(source, since: received), !received.excludedApps.isExcluded(bundleID) else { return }
            press = (button, location, bundleID)
            log.record(
                event: Self.clickKind, identifier: nil,
                value: ClickValue(
                    bundleID: bundleID, button: button, clickCount: clickCount, modifiers: modifiers.isEmpty ? nil : modifiers,
                    x: location.x, y: location.y, target: target
                ),
                bundleID: bundleID, at: date, under: received
            )
        case .mouseUp(let button, let location):
            guard let press, press.button == button else { return }
            self.press = nil
            guard hypot(location.x - press.location.x, location.y - press.location.y) >= Self.dragDistance else { return }
            let front = await context.front()
            guard log.configuration.allows(source, since: received) else { return }
            guard !front.isPrivateWindow else { return }
            log.record(
                event: Self.dragKind, identifier: nil,
                value: DragValue(
                    bundleID: press.bundleID, button: button, fromX: press.location.x, fromY: press.location.y, toX: location.x, toY: location.y
                ),
                bundleID: press.bundleID, at: date, under: received
            )
        case .keyDown(let characters, let name, let keyCode, let modifiers, let isRepeat, let process):
            // A key belongs to the app it was sent to; an app's panel that takes keys without
            // coming to the front is not the app in front.
            let bundleID: String?
            if let process {
                // A process that is gone cannot say its app, and the app in front is not it.
                guard let app = context.bundleID(process) else { return }
                bundleID = app
            } else {
                bundleID = await context.front().bundleID
            }
            guard log.configuration.allows(source, since: received) else { return }
            await keyDown(
                characters: characters, name: name, keyCode: keyCode, modifiers: modifiers, isRepeat: isRepeat, isCommand: source == nil,
                bundleID: bundleID, at: date, received: received
            )
        case .clipboard(let types, let text, let files, let since):
            // What is copied in a private window is not kept. The clipboard is only looked
            // at from time to time: a private window found in front at any time since the
            // look before may be where it was copied. Events are handled in order, so one
            // made before the look has been handled.
            let front = await context.front()
            guard log.configuration.allows(source, since: received) else { return }
            guard !front.isPrivateWindow else { return sawPrivateWindow(at: date) }
            guard !received.excludedApps.isExcluded(front.bundleID) else { return }
            let copiedAfter = since ?? date.addingTimeInterval(-InputEventMonitor.clipboardCheckInterval)
            if let privateWindowSeen, privateWindowSeen >= copiedAfter { return }
            let redacted = text.map(SecretRedactor.redact)
            let isTruncated = (redacted?.count ?? 0) > Self.maximumClipboardLength
            log.record(
                event: Self.clipboardKind, identifier: nil,
                value: ClipboardValue(
                    bundleID: front.bundleID, types: types, text: redacted.map { String($0.prefix(Self.maximumClipboardLength)) }, isTruncated: isTruncated ? true : nil,
                    files: files.isEmpty ? nil : files.map { ClipboardValue.File(path: $0.path(percentEncoded: false), name: $0.lastPathComponent) }
                ),
                bundleID: front.bundleID, at: date, under: received
            )
        }
    }

    /// Writes what was typed so far, as when the app in front changes.
    private func finishBurst() {
        timeoutNumber += 1
        typingTimeout?.cancel()
        typingTimeout = nil
        guard let typing else { return }
        self.typing = nil
        guard !typing.text.isEmpty || typing.deletedBefore > 0 else { return }
        log.record(
            event: Self.typedTextKind, identifier: nil,
            value: TypedTextValue(
                bundleID: typing.bundleID, text: SecretRedactor.redact(typing.text), deletedBefore: typing.deletedBefore > 0 ? typing.deletedBefore : nil,
                duration: typing.last.timeIntervalSince(typing.start)
            ),
            bundleID: typing.bundleID, at: typing.start, under: typing.received
        )
    }

    private func keyDown(
        characters: String, name: String, keyCode: UInt16, modifiers: [InputEvent.Modifier], isRepeat: Bool, isCommand: Bool,
        bundleID: String?, at date: Date, received: RecordingConfiguration
    ) async {
        // Keys sent to another app end the typing before them: what follows is typed there.
        if let typing, typing.bundleID != bundleID { finishBurst() }
        if received.excludedApps.isExcluded(bundleID) { return }
        let scalar = characters.unicodeScalars.first
        let isDelete = keyCode == UInt16(kVK_Delete)
        // Keys that do something rather than type: with Command or Control held, and
        // Return, Tab and Escape.
        if isCommand {
            finishBurst()
            guard !isRepeat else { return }
            let front = await context.front()
            guard log.configuration.allows(nil, since: received) else { return }
            guard !front.isPrivateWindow else { return sawPrivateWindow(at: date) }
            log.record(
                event: Self.keyPressKind, identifier: nil,
                value: KeyPressValue(
                    bundleID: bundleID, keys: InputEvent.Modifier.symbols(modifiers) + InputEvent.keyName(keyCode: keyCode, character: name),
                    keyCode: keyCode, modifiers: modifiers.isEmpty ? nil : modifiers
                ),
                bundleID: bundleID, at: date, under: received
            )
            return
        }
        // Arrows and function keys move about; what is typed after them is elsewhere.
        let isFunctionKey = scalar.map { (0xF700...0xF8FF).contains($0.value) } ?? false
        if isFunctionKey {
            finishBurst()
            return
        }
        guard isDelete || scalar.map({ $0.value >= 0x20 && $0.value != 0x7F }) == true else { return }
        // The window in front can change within the app, to a private one, without the app
        // changing: each key is asked about.
        let front = await context.front()
        guard log.configuration.allows(.typedText, since: received) else { return }
        guard !front.isPrivateWindow else {
            sawPrivateWindow(at: date)
            finishBurst()
            return
        }
        if typing == nil {
            guard !context.isSecureEntry() else { return }
            typing = Typing(received: received, start: date, last: date, bundleID: bundleID)
        }
        if isDelete {
            if typing?.text.isEmpty == true { typing?.deletedBefore += 1 } else { typing?.text.removeLast() }
        } else {
            typing?.text += characters
        }
        if let last = typing?.last { typing?.last = max(last, date) }
        typingTimeout?.cancel()
        timeoutNumber += 1
        typingTimeout = Task { [weak self, clock, typingPause, timeoutNumber, work] in
            do { try await clock.sleep(for: typingPause) } catch { return }
            work.add { [weak self] in await self?.timeout(timeoutNumber) }
        }
    }

    private func timeout(_ number: Int) {
        if number == timeoutNumber { finishBurst() }
    }
}
