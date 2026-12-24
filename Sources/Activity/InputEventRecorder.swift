import Carbon
import Foundation
import OSLog
import Synchronization

/// Turns the user's input into events of the activity log: clicks and drags with what
/// was under the pointer, key presses that are commands, what was typed, and what was
/// copied.
///
/// Typed characters are gathered and written when typing stops for a few seconds or the
/// user does something else: a run of typing, one event for each app it was typed in.
/// One function ends a run and writes it (`endRun`), and everything that ends typing
/// comes to it in the order of the events. Nothing of a run is written when one of its
/// keys is not kept, because the system's secure input was on, a password field or an
/// excluded app had the keyboard, or nothing told who had it: what was typed around such
/// a key is not whole, and a part of a secret is not known as one. A run is written whole
/// at its end or not at all. Text that looks like a secret is replaced before it is stored.
actor InputEventRecorder {
    static let clickKind = "click"
    static let dragKind = "drag"
    static let keyPressKind = "keyPress"
    static let typedTextKind = "typedText"
    static let clipboardKind = "clipboardChanged"

    /// Typing that stops for this long is written.
    private let typingPause: Duration
    /// As many typed keys, characters and deletions, are held of a run at most. A run with
    /// more is not stored: what is held of typing that never pauses does not grow without
    /// end, and a run is never written in parts. It is a bound on memory, not a tuned
    /// value: at five keys a second it is over half an hour of typing with no pause of
    /// 3 s, no Return and no click.
    static let maximumRunLength = 10_000
    private let maximumRunLength: Int
    /// How often the log says how much typing was not kept.
    private static let countInterval = Duration.seconds(3600)
    private let clock: any Clock<Duration>
    /// A timeout, app activation or change of preferences cannot interrupt a handler
    /// while it waits for the app in front.
    private let work = OrderedTasks(priority: .userInitiated)
    private let waiting = Mutex(Waiting())
    /// How many events may wait. An app that answers slowly about each press holds the
    /// events behind it; what a person does in the seconds that a question may take is far
    /// less than this, so the limit is met only when the recorder cannot keep up, and
    /// what waits then, with its text, does not grow without end.
    static let maximumWaitingCount = 256
    /// As long after an event may the answer to its question come. An answer tells what
    /// holds when the app asked reads it, not when the event was received, and the later
    /// it comes, the more can have changed: while the accessibility process starts or is
    /// kept waiting, another app can come to the front, and its element would be given
    /// as the one that had the keyboard at the key. The limit is that of one request of
    /// the Accessibility API in the process (`AccessibilityMessaging.timeout`): an app
    /// that answers at all answers within it. A question reaches the process in under
    /// 0.1 ms and its answer comes back in under 0.2 ms (99th percentile, measured with a
    /// process of the tests'), so the limit is over a thousand times the way there and back.
    static let answerLimit = Duration.milliseconds(250)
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

    /// What a key does in the record.
    enum KeyRole: Sendable {
        /// A key that does something: with Command or Control held, and Return, Tab and
        /// Escape. It is recorded and ends the typing before it.
        case command
        /// What only ends the typing before it: a command key that repeats, and an arrow
        /// or function key, after which what is typed is elsewhere.
        case endsTyping
        /// A character typed while the system's secure input is on. It is not kept, and
        /// nothing of the run of typing it is in.
        case secret
        /// A character, or Delete, which takes the last one away.
        case typed
        /// A key that neither types nor does something the record keeps.
        case none

        /// Whether the element that has the keyboard is asked about for the key.
        var asksWhoHasTheKeyboard: Bool { self == .command || self == .typed }
    }

    static func role(characters: String, keyCode: UInt16, isCommand: Bool, isRepeat: Bool, isSecureInputOn: Bool) -> KeyRole {
        if isCommand { return isRepeat ? .endsTyping : .command }
        let scalar = characters.unicodeScalars.first
        if scalar.map({ (0xF700...0xF8FF).contains($0.value) }) == true { return .endsTyping }
        guard keyCode == UInt16(kVK_Delete) || scalar.map({ $0.value >= 0x20 && $0.value != 0x7F }) == true else { return .none }
        return isSecureInputOn ? .secret : .typed
    }

    private struct Typing {
        var text = ""
        var deletedBefore = 0
        let received: RecordingConfiguration
        let start: Date
        var last: Date
        /// The app in front when the burst began. A key received with another app in
        /// front begins another burst.
        let front: String?
        /// The app the burst is recorded under: the app of the element that had the
        /// keyboard at each of its keys. A key under another app begins another burst.
        let bundleID: String?
    }

    /// What was typed from one end of typing to the next: a pause, a key that does
    /// something, a press. It is written at its end, and only when every typed key of
    /// it was kept.
    private struct Run {
        /// The bursts that ended inside the run, where the keyboard went to another app.
        var bursts: [Typing] = []
        /// Whether a typed key of the run was not kept. Nothing of the run is written then.
        var isSpoiled = false
        /// When the last typed key of the run was received, kept or not.
        var last: Date?
        /// How many typed keys of the run were kept, characters and deletions.
        var length = 0
    }

    /// Why a typed key is not kept.
    private enum Loss {
        /// Nothing told who had the keyboard: no answer came within `answerLimit`, or one
        /// came that says it is not known.
        case unanswered(wasLate: Bool)
        /// The system's secure input was on.
        case secureInput
        /// A password field or an excluded app had the keyboard.
        case hidden
    }

    /// How much typing was not kept, for the log: numbers only, no text and no app.
    private struct Counts {
        var keys = 0, unanswered = 0, late = 0, secureInput = 0, hidden = 0, tooLong = 0, divided = 0
        var runs = 0, spoiledRuns = 0
    }

    /// A question that waits for its answer, and what gives it up.
    private struct Question {
        let source: RecordingSwitch?
        let received: RecordingConfiguration
        let abandon: @Sendable () -> Void
    }

    private struct Waiting {
        /// How many events wait to be handled.
        var count = 0
        /// Whether the last event received was left out because too many waited.
        var isOver = false
        /// How many events were left out because too many waited, since the last count.
        var leftOut = 0
        /// The last typed key that was left out since an event was taken: when it was
        /// received, and its number.
        var lastTypedLeftOut: (date: Date, number: UInt64)?
        /// The excluded apps of the choices last given; `nil` before the first.
        var exclusions: Set<String>?
        /// How many typed keys were received, recorded or not: each has its number.
        var typed: UInt64 = 0
        var number: UInt64 = 0
        /// The questions of the events that wait, by a number of their own.
        var questions: [UInt64: Question] = [:]
    }

    private let log: ActivityRecorder
    private let context: InputContext
    private var timeoutNumber = 0
    /// The burst that is typed now, and the run it is in.
    private var typing: Typing?
    private var run = Run()
    private var counts = Counts()
    /// Waits to write the counts, from the first thing counted.
    private var countTimer: Task<Void, Never>?
    private var typingTimeout: Task<Void, Never>?
    /// The button held, where it was pressed, and the app the press went to, which a drag
    /// belongs to.
    private var press: (button: InputEvent.MouseButton, location: CGPoint, bundleID: String?)?

    /// - Parameter context: What is asked about the Mac when the user does something.
    init(
        log: ActivityRecorder, context: InputContext, clock: any Clock<Duration>, typingPause: Duration = .seconds(3),
        maximumRunLength: Int = InputEventRecorder.maximumRunLength
    ) {
        self.maximumRunLength = maximumRunLength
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
        // A typed key has its number before anything else is done for it, and before
        // anything that can take long (the app in front, secure input, the questions):
        // from here on the end of a pause knows of the key, which has not come to the
        // queue yet (`restartPause`).
        var typedNumber: UInt64?
        if case .keyDown(let characters, _, let keyCode, _, let isRepeat) = event,
           Self.role(characters: characters, keyCode: keyCode, isCommand: event.recordingSwitch == nil, isRepeat: isRepeat, isSecureInputOn: false) == .typed {
            typedNumber = waiting.withLock { waiting in
                waiting.typed += 1
                return waiting.typed
            }
        }
        let typed = typedNumber
        // The time an answer about this event has, counted from here on the clock that
        // does not go back: before the app in front, secure input and the excluded
        // processes are read, which can take long.
        let clock = clock
        let limit = Self.answerDeadline(on: clock)
        let received = log.configuration
        guard received.allows(event.recordingSwitch, since: received) else { return nil }
        // The app in front is taken now, not when the events before this one have been
        // handled, and not in a later turn of the main thread: by then another app may be
        // in front.
        let front = event.belongsToAppInFront ? context.frontBundleID() : nil
        let role: KeyRole = if case .keyDown(let characters, _, let keyCode, _, let isRepeat) = event {
            Self.role(
                characters: characters, keyCode: keyCode, isCommand: event.recordingSwitch == nil, isRepeat: isRepeat,
                isSecureInputOn: context.isSecureInputOn()
            )
        } else {
            .none
        }
        // An event over the limit is left out. Where it is left out, in the order of the
        // events, the run of typing is one with a key that was not kept, so nothing of
        // it is written, and the press ends, so no release is joined to a press it does
        // not belong to.
        let (isTaken, isFirstLeftOut, spoils, leftOutUntil) = waiting.withLock { waiting -> (Bool, Bool, Bool, (date: Date, number: UInt64)?) in
            guard waiting.count < Self.maximumWaitingCount else {
                defer { waiting.isOver = true }
                waiting.leftOut += 1
                // Only a typed key that is left out makes the typing not whole.
                let isFirstTyped = typed != nil && waiting.lastTypedLeftOut == nil
                if let typed { waiting.lastTypedLeftOut = (date, typed) }
                return (false, !waiting.isOver, isFirstTyped, nil)
            }
            waiting.count += 1
            // The first event taken after typed keys were left out carries the time of
            // the last of them, in the order of the events.
            defer { waiting.lastTypedLeftOut = nil }
            waiting.isOver = false
            return (true, false, false, waiting.lastTypedLeftOut)
        }
        guard isTaken else {
            if isFirstLeftOut {
                Self.logger.error("More than \(Self.maximumWaitingCount, privacy: .public) input events wait to be handled; events are left out until fewer wait.")
            }
            if isFirstLeftOut || spoils {
                let key = spoils ? typed.map { (date, $0) } : nil
                work.add { await self.leaveOut(typed: key) }
            }
            return nil
        }
        // What is asked about the event is asked now, in this turn and before anything
        // waits: the events before it can take long to handle, and by then another
        // element has the keyboard and another window is at the place. The answer is
        // joined to the event when its turn comes, so the records keep the order of the
        // events. A question has its own time limit from now, so the events that wait
        // do not add theirs up, and a question whose event is no longer recorded when
        // its turn comes ends by that limit.
        // An answer that comes later than `answerLimit` after the event was received is
        // none: it would tell who has the keyboard, or what is at the place, some time
        // after the event. The question is given that time before it is put, and its
        // answer is judged by it at the moment it arrives (`Pending`): an answer that
        // arrived in time is the answer, whatever runs after it and whenever it is
        // taken, and one that arrived late is none, whether or not the task below has
        // run. That task only ends the wait of a handler whose answer does not come.
        var keyboard: Pending<Excludable<KeyboardTarget>>?
        var element: Pending<Excludable<InputElement>>?
        if role.asksWhoHasTheKeyboard {
            keyboard = context.keyboard(context.excludedProcesses(received.excludedApps), limit.isOver)
        } else if case .mouseDown(_, let location, _, _) = event {
            element = context.element(location, context.excludedProcesses(received.excludedApps), limit.isOver)
        }
        let asked = (keyboard, element)
        if keyboard?.isGiven == false || element?.isGiven == false {
            Task {
                guard await limit.wait() else { return }
                asked.0?.giveUp()
                asked.1?.giveUp()
            }
        }
        // A handler that waits for an answer when its event is no longer recorded stops
        // waiting: the question is given up (`configure`).
        let number: UInt64? = keyboard == nil && element == nil ? nil : waiting.withLock { waiting in
            waiting.number += 1
            waiting.questions[waiting.number] = Question(source: event.recordingSwitch, received: received) {
                asked.0?.giveUp()
                asked.1?.giveUp()
            }
            return waiting.number
        }
        return work.add {
            if let leftOutUntil { await self.leaveOut(typed: leftOutUntil) }
            await self.handle(event, at: date, received: received, front: front, role: role, typed: typed, keyboard: asked.0, element: asked.1)
            self.waiting.withLock { waiting in
                waiting.count -= 1
                if let number { waiting.questions[number] = nil }
            }
        }
    }

    /// The end of the time an answer may take, counted from now on `clock`.
    /// - Returns: `isOver` tells whether that time has passed; `wait` returns when it has,
    ///   `false` when the wait was given up.
    private nonisolated static func answerDeadline<Time: Clock<Duration>>(on clock: Time) -> (isOver: @Sendable () -> Bool, wait: @Sendable () async -> Bool) {
        let end = clock.now.advanced(by: answerLimit)
        return ({ clock.now >= end }, { (try? await clock.sleep(until: end, tolerance: nil)) != nil })
    }

    /// Events were left out here: the release of the button held may be among them, so
    /// the press ends. With a typed key among them, the run of typing is not whole: it is
    /// called for the first typed key left out, and again with the last one before the
    /// first event taken after them, so that the pause that ends the run is counted from
    /// the last typed key left out. Other events left out take nothing from the typing.
    private func leaveOut(typed: (date: Date, number: UInt64)?) {
        press = nil
        guard let typed else { return }
        beginTypedKey(at: typed.date, number: typed.number)
        spoilRun()
        startCountTimer()
    }

    private static let logger = Logger(subsystem: "Activity", category: "InputEventRecorder")

    /// A pause, typed text turned off and a change of the excluded apps end the run, as an
    /// item in the order of the events: it was typed under the choices before, so it is
    /// written by the rule of every run, when every key of it was kept, and under those
    /// choices. The events received before the change are handled to their end with the
    /// answers that have come, and recorded under the choices they were received under:
    /// none is skipped. Only the questions still without an answer, of the events that are
    /// no longer recorded, are given up, so that their handlers do not wait for answers
    /// through a pause; an answer that has come stays (`Pending.give`). A typed key whose
    /// question was given up is a key without an answer, and nothing of its run is stored.
    nonisolated func configure(_ choices: RecordingConfiguration) {
        let (endsRun, abandoned) = waiting.withLock { waiting in
            let endsRun = choices.isPaused || choices.turnedOff.contains(.typedText) || waiting.exclusions != choices.excludedBundleIDs
            waiting.exclusions = choices.excludedBundleIDs
            // The run in which typed keys were left out ends here: what is typed in the
            // next run does not go on from them, and the next run begins whole.
            if endsRun { waiting.lastTypedLeftOut = nil }
            if choices.isPaused { waiting.isOver = false }
            return (endsRun, waiting.questions.values.filter { !choices.allows($0.source, since: $0.received) })
        }
        for question in abandoned { question.abandon() }
        work.add { await self.apply(choices, endsRun: endsRun) }
    }

    private func apply(_ choices: RecordingConfiguration, endsRun: Bool) {
        if endsRun { endRun() }
        if choices.isPaused || choices.excludedApps.isExcluded(press?.bundleID) { press = nil }
    }

    /// Ends the run of typing, in the order of the events: before the Mac sleeps, before
    /// the app quits, and before what was recorded is read or deleted as a whole.
    @discardableResult
    nonisolated func endTyping() -> Task<Void, Never> {
        work.add { await self.endRun() }
    }

    /// - Parameters:
    ///   - front: The app that was in front when the event was received, for an event
    ///     that belongs to it.
    ///   - role: What a key does in the record.
    ///   - keyboard: The answer to which element had the keyboard when a key was received.
    ///   - element: The answer to what was under a press when it was received.
    private func handle(
        _ event: InputEvent, at date: Date, received: RecordingConfiguration, front: String?, role: KeyRole,
        typed: UInt64?, keyboard: Pending<Excludable<KeyboardTarget>>?, element: Pending<Excludable<InputElement>>?
    ) async {
        switch event {
        case .mouseDown(let button, let location, let clickCount, let modifiers):
            endRun()
            // A press in an excluded app starts no drag either.
            press = nil
            let bundleID: String?
            let target: InputElement?
            switch await element?.value ?? .unanswered {
            // Nothing is read of what an excluded app shows at the place, and its press is
            // not recorded.
            case .answered(.excluded): return
            // A click belongs to the app it lands in, which is not yet in front when the
            // click brings it forward. An element that was found and whose process names
            // no app is of no known app, as a key is.
            case .answered(.value(let found)):
                (bundleID, target) = (found.bundleID, found)
                guard !received.excludedApps.isExcluded(bundleID) else { return }
            // Nothing tells what the press was on: no answer came in time, nothing was
            // found at the place, the request for it failed, or the question was given
            // up at a pause. As a key press without an answer, it is recorded
            // with no app and without what was under it, never as the app in front's,
            // which it may not be; and not at all when the app in front is excluded.
            case .unanswered:
                guard !received.excludedApps.isExcluded(front) else { return }
                (bundleID, target) = (nil, nil)
            }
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
        case .keyDown(let characters, let name, let keyCode, let modifiers, _):
            await keyDown(
                role, characters: characters, name: name, keyCode: keyCode, modifiers: modifiers, front: front, keyboard: keyboard,
                at: date, number: typed ?? 0, received: received
            )
        case .clipboard(let types, let text, let files, let apps):
            // The pasteboard does not say who copied. A copy is of the one app that was in
            // front while it was made; when several were, it names none, and it is not
            // recorded when one of them is excluded and may have made it.
            guard !apps.contains(where: received.excludedApps.isExcluded) else { return }
            let bundleID = apps.isEmpty ? front : apps.count == 1 ? apps.first : nil
            guard !received.excludedApps.isExcluded(bundleID) else { return }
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

    /// Ends the burst that is typed now; the run goes on. The burst is written with the run.
    private func cutBurst() {
        guard let typing else { return }
        self.typing = nil
        if !typing.text.isEmpty || typing.deletedBefore > 0 { run.bursts.append(typing) }
    }

    /// A typed key comes to its turn, kept or not. A pause in typing is counted between
    /// the times the keys were received, not the times their answers came: a key received
    /// after a pause begins another run, however late the answer of the key before it.
    private func beginTypedKey(at date: Date, number: UInt64) {
        if let last = run.last, Duration.seconds(date.timeIntervalSince(last)) >= typingPause { endRun() }
        run.last = max(run.last ?? date, date)
        restartPause(afterTyped: number)
    }

    /// A typed key of the run is not kept, and so nothing of the run.
    private func lose(_ loss: Loss, at date: Date, number: UInt64) {
        beginTypedKey(at: date, number: number)
        counts.keys += 1
        switch loss {
        case .unanswered(let wasLate):
            counts.unanswered += 1
            if wasLate { counts.late += 1 }
        case .secureInput: counts.secureInput += 1
        case .hidden: counts.hidden += 1
        }
        startCountTimer()
        spoilRun()
    }

    /// Nothing of the run is written, neither what was typed before nor what is typed
    /// after, until the run ends. What was typed around a key that is missing is not
    /// whole, so a secret in it would not be known as one.
    private func spoilRun() {
        typing = nil
        run.bursts = []
        run.length = 0
        run.isSpoiled = true
    }

    /// The one end of a run of typing, and the one place that writes typed text: one
    /// event for each of the run's bursts, unless a typed key of it was not kept. It runs
    /// in the order of the events, so every key before it has its answer.
    private func endRun() {
        timeoutNumber += 1
        typingTimeout?.cancel()
        typingTimeout = nil
        cutBurst()
        let ended = run
        run = Run()
        guard ended.isSpoiled || !ended.bursts.isEmpty else { return }
        counts.runs += 1
        startCountTimer()
        guard !ended.isSpoiled else {
            counts.spoiledRuns += 1
            return
        }
        let texts = ended.bursts.map { SecretRedactor.redact($0.text) }
        // Each event is checked for secrets alone. A run of several events can hold a
        // secret that none of them holds: one typed across a key that went to another
        // app or to none. Then the text of the run, joined in the order it was typed,
        // is not what the events give joined, and nothing of the run is stored.
        guard texts.count == 1 || SecretRedactor.redact(ended.bursts.map(\.text).joined()) == texts.joined() else {
            counts.spoiledRuns += 1
            counts.divided += 1
            return
        }
        // The run is given to the log as one change: all of its events are stored, or none.
        log.record(
            events: Self.typedTextKind,
            zip(ended.bursts, texts).map { typing, text in
                (
                    TypedTextValue(
                        bundleID: typing.bundleID, text: text, deletedBefore: typing.deletedBefore > 0 ? typing.deletedBefore : nil,
                        duration: typing.last.timeIntervalSince(typing.start)
                    ),
                    typing.bundleID, typing.start, typing.received
                )
            }
        )
    }

    /// The run ends when nothing is typed for `typingPause` from now. The time of a key
    /// that follows decides first (`beginTypedKey`); this writes a run that nothing
    /// follows. It carries the number of the typed key whose turn set it, and ends the
    /// run only when no typed key was received after that one: a key received meanwhile,
    /// also one that is not in the queue yet when the pause's item is added, has its
    /// number already, and its own turn decides by the times of the keys.
    private func restartPause(afterTyped typed: UInt64) {
        typingTimeout?.cancel()
        timeoutNumber += 1
        typingTimeout = Task { [weak self, clock, typingPause, timeoutNumber, work] in
            do { try await clock.sleep(for: typingPause) } catch { return }
            work.add { [weak self] in await self?.timeout(timeoutNumber, afterTyped: typed) }
        }
    }

    /// Has the counts written `countInterval` after the first thing counted.
    private func startCountTimer() {
        guard countTimer == nil else { return }
        countTimer = Task { [weak self, clock, work] in
            do { try await clock.sleep(for: Self.countInterval) } catch { return }
            work.add { [weak self] in await self?.writeCounts() }
        }
    }

    /// Says in the log how much typing was not kept since the last line, and why: how
    /// often the rule of the run costs typing on this Mac. No text and no app.
    private func writeCounts() {
        countTimer = nil
        let leftOut = waiting.withLock { waiting in
            defer { waiting.leftOut = 0 }
            return waiting.leftOut
        }
        let counted = counts
        counts = Counts()
        Self.logger.notice("Typed keys handled in the last hour: \(counted.keys, privacy: .public). Not kept: \(counted.unanswered, privacy: .public) without an answer about who had the keyboard (of them \(counted.late, privacy: .public) with none within \(Self.answerLimit, privacy: .public), the others because it could not be told or the question was given up), \(counted.secureInput, privacy: .public) with secure input on, \(counted.hidden, privacy: .public) in a password field or an excluded app. Runs of typing: \(counted.runs, privacy: .public), not stored: \(counted.spoiledRuns, privacy: .public), of them \(counted.tooLong, privacy: .public) for more than \(self.maximumRunLength, privacy: .public) keys and \(counted.divided, privacy: .public) for a secret typed across two apps. Events left out because too many waited: \(leftOut, privacy: .public).")
    }

    /// Whose a key is, from the answer to which element had the keyboard when it was received.
    private enum KeyOwner {
        /// The app the key is recorded under; `nil` when the element's process names none.
        /// Such a key is recorded, with no app, also when an excluded app is in front:
        /// the element that has the keyboard was found and is of a process that is none
        /// of the excluded apps' (the tool answers `excluded` for those), so the key is
        /// not known to be an excluded app's, and only what is known to be one's is left
        /// out. This is decided; see the notes of the reviews.
        case app(String?)
        /// An excluded app's, or this app's: nothing of the key is recorded.
        case excluded
        /// A password field of the app had the keyboard: what is typed is not kept.
        case secret(String?)
        /// There was no answer.
        case unknown
    }

    /// A key belongs to the app of the element that has the keyboard: a panel that takes
    /// keys without coming to the front is not the app in front, and it is asked about
    /// also when the app in front is excluded. Only when no element is known is the key
    /// of the app in front.
    private static func owner(of answer: Asked<Excludable<KeyboardTarget>>, front: String?, excluded: ExcludedApps) -> KeyOwner {
        switch answer {
        case .unanswered: return .unknown
        case .answered(.excluded): return .excluded
        case .answered(.value(let target)):
            let bundleID = target.app(orFront: front)
            if excluded.isExcluded(bundleID) { return .excluded }
            return target.isSecret ? .secret(bundleID) : .app(bundleID)
        }
    }

    private func keyDown(
        _ role: KeyRole, characters: String, name: String, keyCode: UInt16, modifiers: [InputEvent.Modifier], front: String?,
        keyboard: Pending<Excludable<KeyboardTarget>>?, at date: Date, number: UInt64, received: RecordingConfiguration
    ) async {
        // Keys received with another app in front end the burst before them: what
        // follows is typed there. The run goes on, and nothing of it is written before
        // its end, when every key of it is known to be kept.
        if let typing, typing.front != front { cutBurst() }
        switch role {
        case .none: return
        case .endsTyping:
            endRun()
            return
        case .secret:
            lose(.secureInput, at: date, number: number)
            return
        case .command:
            endRun()
            let owner = Self.owner(of: await keyboard?.value ?? .unanswered, front: front, excluded: received.excludedApps)
            let bundleID: String?
            switch owner {
            // A key that does something in a password field is not what is typed there.
            case .app(let app), .secret(let app): bundleID = app
            case .excluded: return
            // Nothing tells whose the key is. It is recorded with no app: only what is
            // known to be an excluded app's is left out. The app in front is not written
            // as its app, because a panel of another app may have had the keyboard; but
            // when the app in front is excluded, that is the one thing known, and the
            // key is left out as its key.
            case .unknown:
                guard !received.excludedApps.isExcluded(front) else { return }
                bundleID = nil
            }
            log.record(
                event: Self.keyPressKind, identifier: nil,
                value: KeyPressValue(
                    bundleID: bundleID, keys: InputEvent.Modifier.symbols(modifiers) + InputEvent.keyName(keyCode: keyCode, character: name),
                    keyCode: keyCode, modifiers: modifiers.isEmpty ? nil : modifiers
                ),
                bundleID: bundleID, at: date, under: received
            )
            return
        case .typed: break
        }
        let owner = Self.owner(of: await keyboard?.value ?? .unanswered, front: front, excluded: received.excludedApps)
        // Every key has its own answer. A key of an excluded app, a key typed into a
        // password field, and a key without an answer, which may be either, are not kept,
        // and nothing of the run they are in.
        guard case .app(let bundleID) = owner else {
            if case .unknown = owner { return lose(.unanswered(wasLate: keyboard?.wasLate == true), at: date, number: number) }
            return lose(.hidden, at: date, number: number)
        }
        beginTypedKey(at: date, number: number)
        counts.keys += 1
        startCountTimer()
        guard !run.isSpoiled else { return }
        // More than a run may hold: the run is not stored.
        run.length += 1
        guard run.length <= maximumRunLength else {
            counts.tooLong += 1
            return spoilRun()
        }
        // The keyboard went to another app without anything that ends typing.
        if let typing, typing.bundleID != bundleID { cutBurst() }
        if typing == nil { typing = Typing(received: received, start: date, last: date, front: front, bundleID: bundleID) }
        if keyCode == UInt16(kVK_Delete) {
            if typing?.text.isEmpty == true { typing?.deletedBefore += 1 } else { typing?.text.removeLast() }
        } else {
            typing?.text += characters
        }
        if let last = typing?.last { typing?.last = max(last, date) }
    }

    private func timeout(_ number: Int, afterTyped typed: UInt64) {
        if number == timeoutNumber, waiting.withLock({ $0.typed }) == typed { endRun() }
    }
}
