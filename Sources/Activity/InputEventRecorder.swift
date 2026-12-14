import Carbon
import Foundation
import OSLog
import Synchronization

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
    private let clock: any Clock<Duration>
    /// A timeout, app activation or change of preferences cannot interrupt a handler
    /// while it waits for the app in front.
    private let work = OrderedTasks(priority: .userInitiated)
    /// How many events wait to be handled, and whether the last one received was left out
    /// because too many waited.
    private let waiting = Mutex<(count: Int, isOver: Bool)>((0, false))
    /// How many events may wait. An app that answers slowly about each press holds the
    /// events behind it; what a person does in the seconds that a question may take is far
    /// less than this, so the limit is met only when the recorder cannot keep up, and
    /// what waits then, with its text, does not grow without end.
    static let maximumWaitingCount = 256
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
        /// Whether the burst is kept. It is not when nothing told, at its start, whether a
        /// password field had the keyboard: then no part of it is gathered or recorded, up
        /// to the end that every burst has, so that the rest of a secret is not kept as
        /// the start of another burst.
        var isKept = true
        var text = ""
        var deletedBefore = 0
        let received: RecordingConfiguration
        let start: Date
        var last: Date
        /// The app in front when the burst began. A key received with another app in
        /// front begins another burst.
        let front: String?
        /// The app the burst is recorded under: the app of the element that had the
        /// keyboard when it began.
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

    /// A keystroke received while typing is off must never wait for a handler
    /// that might see the switch on again.
    ///
    /// Called on the main thread in the turn that received the event, so that the app in
    /// front is the one the event happened in.
    @discardableResult
    @MainActor func receive(_ event: InputEvent, at date: Date) -> Task<Void, Never>? {
        let received = log.configuration
        guard received.allows(event.recordingSwitch, since: received) else { return nil }
        // The app in front is taken now, not when the events before this one have been
        // handled, and not in a later turn of the main thread: by then another app may be
        // in front.
        let front = event.belongsToAppInFront ? context.frontBundleID() : nil
        let isSecureInputOn = if case .keyDown = event { context.isSecureInputOn() } else { false }
        // An event over the limit is left out. The typing before it ends where the gap
        // is, so that no text is written as if nothing was typed in between.
        let (isTaken, beginsGap) = waiting.withLock { waiting in
            guard waiting.count < Self.maximumWaitingCount else {
                defer { waiting.isOver = true }
                return (false, !waiting.isOver)
            }
            waiting = (waiting.count + 1, false)
            return (true, false)
        }
        guard isTaken else {
            if beginsGap {
                Self.logger.error("More than \(Self.maximumWaitingCount, privacy: .public) input events wait to be handled; events are left out until fewer wait.")
                work.add { await self.finishBurst() }
            }
            return nil
        }
        return work.add {
            await self.handle(event, at: date, received: received, front: front, isSecureInputOn: isSecureInputOn)
            self.waiting.withLock { $0.count -= 1 }
        }
    }

    private static let logger = Logger(subsystem: "Activity", category: "InputEventRecorder")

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

    /// - Parameter front: The app that was in front when the event was received, for an
    ///   event that belongs to it.
    ///   - isSecureInputOn: Whether the system's secure input was on when a key was received.
    private func handle(_ event: InputEvent, at date: Date, received: RecordingConfiguration, front: String?, isSecureInputOn: Bool) async {
        let source = event.recordingSwitch
        guard log.configuration.allows(source, since: received) else { return }
        switch event {
        case .mouseDown(let button, let location, let clickCount, let modifiers):
            finishBurst()
            // A press in an excluded app starts no drag either.
            press = nil
            // Nothing is read of what an excluded app shows at the place, and its press is
            // not recorded.
            guard case .value(let target) = await context.element(location, received.excludedApps) else { return }
            // A click belongs to the app it lands in, which is not yet in front when the
            // click brings it forward.
            let bundleID = target?.bundleID ?? front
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
            log.record(
                event: Self.dragKind, identifier: nil,
                value: DragValue(
                    bundleID: press.bundleID, button: button, fromX: press.location.x, fromY: press.location.y, toX: location.x, toY: location.y
                ),
                bundleID: press.bundleID, at: date, under: received
            )
        case .keyDown(let characters, let name, let keyCode, let modifiers, let isRepeat):
            await keyDown(
                characters: characters, name: name, keyCode: keyCode, modifiers: modifiers, isRepeat: isRepeat, isCommand: source == nil,
                front: front, isSecureInputOn: isSecureInputOn, at: date, received: received
            )
        case .clipboard(let types, let text, let files):
            let bundleID = front
            guard log.configuration.allows(source, since: received), !received.excludedApps.isExcluded(bundleID) else { return }
            let redacted = text.map(SecretRedactor.redact)
            let isTruncated = (redacted?.count ?? 0) > Self.maximumClipboardLength
            log.record(
                event: Self.clipboardKind, identifier: nil,
                value: ClipboardValue(
                    bundleID: bundleID, types: types, text: redacted.map { String($0.prefix(Self.maximumClipboardLength)) }, isTruncated: isTruncated ? true : nil,
                    files: files.isEmpty ? nil : files.map { ClipboardValue.File(path: $0.path(percentEncoded: false), name: $0.lastPathComponent) }
                ),
                bundleID: bundleID, at: date, under: received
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
        guard typing.isKept, !typing.text.isEmpty || typing.deletedBefore > 0 else { return }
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
        front: String?, isSecureInputOn: Bool, at date: Date, received: RecordingConfiguration
    ) async {
        // Keys received with another app in front end the typing before them: what
        // follows is typed there.
        if let typing, typing.front != front { finishBurst() }
        if received.excludedApps.isExcluded(front) { return }
        let scalar = characters.unicodeScalars.first
        let isDelete = keyCode == UInt16(kVK_Delete)
        // Keys that do something rather than type: with Command or Control held, and
        // Return, Tab and Escape.
        if isCommand {
            finishBurst()
            guard !isRepeat else { return }
            // A key belongs to the app of the element that has the keyboard: a panel that
            // takes keys without coming to the front is not the app in front. When that
            // is not known, the key is recorded under the app in front.
            let bundleID: String?
            switch await context.keyboard(received.excludedApps) {
            case .answered(.excluded): return
            case .answered(.value(let target)): bundleID = target.app(orFront: front)
            case .unanswered: bundleID = front
            }
            // The answer can be long in coming. A key does not wait through a pause for
            // recording to be on again.
            guard log.configuration.allows(nil, since: received), !received.excludedApps.isExcluded(bundleID) else { return }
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
        // While the system's secure input is on, what is typed is a secret, also when it
        // came on in the middle of typing: the key is not kept, and what was typed before
        // it ends there.
        if isSecureInputOn {
            finishBurst()
            return
        }
        if typing == nil {
            let keyboard = await context.keyboard(received.excludedApps)
            // The answer can be long in coming. A key does not wait through a pause or
            // through typed text being off for recording to be on again.
            guard log.configuration.allows(.typedText, since: received) else { return }
            switch keyboard {
            case .answered(.excluded): return
            case .answered(.value(let target)):
                let bundleID = target.app(orFront: front)
                guard !target.isSecret, !received.excludedApps.isExcluded(bundleID) else { return }
                typing = Typing(received: received, start: date, last: date, front: front, bundleID: bundleID)
            // Whether a password field has the keyboard is not known.
            case .unanswered: typing = Typing(isKept: false, received: received, start: date, last: date, front: front, bundleID: nil)
            }
        }
        if typing?.isKept == false {
            // Nothing of the burst is held; it ends as every burst does.
        } else if isDelete {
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
