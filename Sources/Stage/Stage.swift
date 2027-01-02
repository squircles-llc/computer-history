#if DEBUG
import AppKit
import CoreVideo
import OSLog

/// The stage: a Debug build's way to be looked at and worked without the user's screen,
/// pointer or keyboard. Launched with `-stage <path of a socket>`, the app makes a display
/// of its own (`StageDisplay`), opens every window there without becoming the active app,
/// and does what the lines written to the socket say: open a window, press a control, move
/// over a point, press a key. A picture of the display, taken by whoever writes the lines,
/// is the window server's own picture of the app.
///
/// One line is one command, and the answer is text; `help` lists the commands. Points are
/// counted from the top left of the stage's display.
///
/// Nothing here moves the pointer or takes the keyboard: events are made in the app and
/// given to its own windows, and a window gets the look of the key window from AppKit's
/// `acquireKeyAppearance` (not in the SDK), not by becoming key.
final class Stage {
    /// The launch argument that names the socket, and so asks for the stage.
    static let argument = "stage"
    /// The launch argument that names the appearance the app is shown in: `Light` or `Dark`.
    static let appearanceArgument = "stageAppearance"
    /// A still demonstration without changing the Mac's accessibility settings.
    static let reduceMotionArgument = "stageReduceMotion"
    /// The launch argument that reads permissions in states from the start, as the
    /// `permission` command reads them later: `screen=refused contacts=notDecided`. What the
    /// app does at launch, such as starting to record, then sees them already.
    static let permissionsArgument = "stagePermissions"

    /// What the stage opens, given by the app once it has launched.
    struct Actions {
        var openTimeline: () -> Void
        /// What the shortcut Add Marker does, which the stage cannot press: it is global.
        var toggleMarker: () -> Void
        /// Opens Settings, at the pane or the row named when one is.
        var openSettings: (SettingsDestination?) -> Void
        var statusMenu: () -> NSMenu
        /// Has the permission monitor ask about every permission again.
        var checkPermissions: () -> Void
        /// Opens one of the alerts a click on a notification opens, by name; answers with
        /// what went wrong, or "ok".
        var openAlert: (String) -> String
        /// Puts these apps, by bundle identifier, on the list of apps for which recording
        /// audio is not suggested, in place of the ones on it.
        /// Sets a list of apps of Settings, `excluded` or `notsuggested`, or the
        /// excluded apps whose recordings show as being deleted, `deleting`; false for another name.
        var setApps: (String, Set<String>) -> Bool
        /// Has a model's store say it is in a state; false for a name that is none.
        var setModel: (String, String) -> Bool
        /// Has Settings read the indexes as standing so; false for a name that is none.
        var setReadiness: (String) -> Bool
        /// Has search read the work on the frames of the last minutes as standing so; false
        /// for a name that is none.
        var setRecentIndexing: (String) -> Bool
        /// Gives a global shortcut, `timeline` or `marker`, other keys (⌃⌥J) or its default
        /// back (`reset`), as the recorder would; false for a name that is none.
        var setShortcut: (String, String) -> Bool
        /// Turns the Recording switch on or off. On the stage the recorders have nothing to read
        /// (`SystemSources.recordingNothing()`), so nothing real is recorded either way.
        var setRecording: (Bool) -> Void
        /// Turns a source's switch on or off: `audio`, or a source by its name in
        /// `RecordingSwitch`; false for a name that is none. Nothing real is recorded either way.
        var setSource: (String, Bool) -> Bool
        /// Has screen capture stand in a state of failure, `start`, `save` or `full`, as if it
        /// had met it; false for a name that is none.
        var setCaptureFailure: (String) -> Bool
        /// Has the sound recorder say that it cannot save, `save` or `full`, or that it saves
        /// again, `none`; false for a name that is none.
        var setSoundFailure: (String) -> Bool
    }

    var actions: Actions?
    /// Where the app keeps its settings on the stage: a store of the stage's own, empty at each
    /// launch, so that a scene never changes the settings of the Debug build itself.
    let preferencesStore: UserDefaults
    private let display: StageDisplay
    private let logger = Logger(subsystem: "Stage", category: "Stage")
    /// The tracking areas the last `hover` was inside, each with its window.
    private var hovered: [(area: NSTrackingArea, window: NSWindow)] = []
    /// The permissions that the `permission` command gave a state, in place of the system's.
    private var permissionStates: [Permission: PermissionState] = [:]
    /// Whether a menu is open: it runs the main run loop itself, in the mode for tracking
    /// events, and reads its events from the queue.
    private var isMenuOpen: Bool { RunLoop.main.currentMode == .eventTracking }

    /// The stage, when the launch arguments ask for one. Without the display there is no
    /// stage, and the app must not open its windows on the user's screen instead: it exits.
    static func requested() -> Stage? {
        guard let path = UserDefaults.standard.string(forKey: argument) else { return nil }
        guard let display = StageDisplay() else { exit(EXIT_FAILURE) }
        return Stage(display: display, socketPath: path)
    }

    private init(display: StageDisplay, socketPath: String) {
        self.display = display
        let storeName = (Bundle.main.bundleIdentifier ?? "app") + ".stage"
        preferencesStore = UserDefaults(suiteName: storeName) ?? .standard
        preferencesStore.removePersistentDomain(forName: storeName)
        installKeyAppearanceAnswers()
        // AppKit takes the appearance from the user's settings, not from a launch argument
        // that names it (`-AppleInterfaceStyle Dark` left the windows light on macOS 27.3).
        if let name = UserDefaults.standard.string(forKey: Self.appearanceArgument) {
            NSApp.appearance = NSAppearance(named: name == "Dark" ? .darkAqua : .aqua)
        }
        permissionStates = Self.initialPermissions()
        do {
            let listener = try UnixSocket.listen(at: socketPath)
            let thread = Thread { [self] in Self.serve(listener) { line in self.answer(line) } }
            thread.name = "Stage"
            thread.start()
        } catch {
            logger.fault("The stage could not listen: \(error)")
            exit(EXIT_FAILURE)
        }
    }

    var screen: NSScreen? { display.screen }

    /// The stage sets and takes back no notification: the system would deliver one set for
    /// later after the stage has quit.
    var noticeCenter: Notices.Center {
        Notices.Center(setDelegate: { _ in }, setCategories: { _ in }, add: { _, _ in }, remove: { _ in })
    }

    // MARK: - Windows

    /// How the app's windows come in on the stage: on its display, in front, with the look
    /// of the key window, and with the app and the keyboard left where they are.
    var foregroundSystem: Foreground.System {
        var system = Foreground.System.real
        system.requestActivation = {}
        system.makeFrontmost = { true }
        system.setActivationPolicy = { _ in }
        system.pointerDisplay = { [self] in screen.map(DisplayFrame.init) }
        system.orderIn = { [self] in bringIn($0) }
        system.orderInWithoutFocus = { [self] in bringIn($0) }
        // An alert runs as AppKit runs it, as the modal window of the app, but on the stage's
        // display: it is laid out and put there before its session begins, so that AppKit does
        // not place it on the user's screen. Its buttons are pressed with `press`.
        system.runModal = { [self] alert in
            alert.layout()
            bringIn(alert.window)
            let response = NSApp.runModal(for: alert.window)
            alert.window.orderOut(nil)
            return response
        }
        // The save panel is placed by AppKit, on the user's screen. The stage does not show
        // it; it is answered as if it were cancelled.
        system.beginSavePanel = { [logger] _, completion in
            logger.error("The stage does not show the save panel")
            completion(.cancel)
        }
        return system
    }

    private func bringIn(_ window: NSWindow) {
        guard let screen else { return logger.fault("AppKit does not know the stage's display") }
        if !screen.frame.contains(window.frame) {
            let area = screen.visibleFrame
            window.setFrameOrigin(NSPoint(x: area.midX - window.frame.width / 2, y: area.midY - window.frame.height / 2))
        }
        window.orderFrontRegardless()
        // AppKit may move a window it orders in to the main screen.
        if !screen.frame.intersects(window.frame) {
            let area = screen.visibleFrame
            window.setFrameOrigin(NSPoint(x: area.midX - window.frame.width / 2, y: area.midY - window.frame.height / 2))
        }
        giveKeyAppearance(to: window)
    }

    /// The four questions AppKit asks a window about the key look (macOS 27.3).
    private static let keyAppearanceQuestions = ["hasKeyAppearance", "_hasKeyAppearance", "_hasActiveAppearance", "_hasActiveAppearanceIgnoringKeyFocus"]
    /// The windows that have the key look for as long as they live.
    private nonisolated(unsafe) static let keyLookWindows = NSHashTable<NSWindow>.weakObjects()
    /// The windows that have the look of an inactive window for as long as they live.
    private nonisolated(unsafe) static let inactiveWindows = NSHashTable<NSWindow>.weakObjects()

    /// Makes `NSWindow` answer yes to each question about the key look for the windows in
    /// `keyLookWindows`, no for those in `inactiveWindows`, and as before for every other window.
    private func installKeyAppearanceAnswers() {
        for question in Self.keyAppearanceQuestions {
            let selector = NSSelectorFromString(question)
            guard let method = class_getInstanceMethod(NSWindow.self, selector) else {
                logger.fault("-[NSWindow \(question, privacy: .public)] is missing: windows on the stage may look inactive")
                continue
            }
            typealias Answer = @convention(c) (NSWindow, Selector) -> Bool
            let original = unsafeBitCast(method_getImplementation(method), to: Answer.self)
            let answer: @convention(block) (NSWindow) -> Bool = { window in
                Self.keyLookWindows.contains(window) || !Self.inactiveWindows.contains(window) && original(window, selector)
            }
            method_setImplementation(method, imp_implementationWithBlock(answer))
        }
    }

    /// Gives `window` the look of the key window for as long as it lives. AppKit's
    /// `acquireKeyAppearance` gives the look and tells the views; AppKit takes it back from
    /// a window that is not key whenever it looks again (a first showing, a change of size),
    /// which is why the window's answers are fixed as well.
    private func giveKeyAppearance(to window: NSWindow) {
        guard !Self.keyLookWindows.contains(window) else { return }
        let acquire = NSSelectorFromString("acquireKeyAppearance")
        guard window.responds(to: acquire) else {
            return logger.fault("-[NSWindow acquireKeyAppearance] is missing: windows on the stage look inactive")
        }
        window.perform(acquire)
        Self.keyLookWindows.add(window)
    }

    /// Takes the look of the key window from every window on the stage, as when another app
    /// is in front: the window's answers about the key look turn to no, and AppKit's
    /// `_sendForcedWindowChangedKeyState` tells its views, such as a list's selection, which
    /// follow it.
    private func takeKeyAppearance() -> String {
        let tell = NSSelectorFromString("_sendForcedWindowChangedKeyState")
        let chosen = windows.filter { Self.keyLookWindows.contains($0) }
        guard !chosen.isEmpty else { return "no window has the key look" }
        for window in chosen {
            Self.keyLookWindows.remove(window)
            Self.inactiveWindows.add(window)
            guard window.responds(to: tell) else { return "-[NSWindow _sendForcedWindowChangedKeyState] is missing" }
            window.perform(tell)
        }
        return "ok"
    }

    /// The app's windows on the stage, the front one first.
    private var windows: [NSWindow] {
        guard let screen else { return [] }
        // An alert's panel is drawn inside a glass window of AppKit's and is not in the window
        // server's list itself; while it runs it is the modal window, in front of the others.
        let listed = (NSWindow.windowNumbers(options: []) ?? []).compactMap { NSApp.window(withWindowNumber: $0.intValue) }
        return ([NSApp.modalWindow].compactMap(\.self) + listed.filter { $0 !== NSApp.modalWindow })
            .filter { $0.isVisible && screen.frame.intersects($0.frame) }
    }

    /// The window that keys go to: the front one that takes keys. A popover takes them once
    /// it is key, which on the stage it never is, so it is taken as it would be.
    private var keyWindow: NSWindow? { windows.first { $0.canBecomeKey || $0.className.contains("Popover") } }

    private func screenPoint(_ x: Double, _ y: Double) -> NSPoint? {
        guard let frame = screen?.frame else { return nil }
        return NSPoint(x: frame.minX + x, y: frame.maxY - y)
    }

    private func window(at point: NSPoint) -> NSWindow? {
        windows.first { $0.frame.contains(point) && !$0.ignoresMouseEvents }
    }

    // MARK: - Permissions

    /// The initial states of the stage and of a UI walkthrough with simulated permissions.
    private static func initialPermissions() -> [Permission: PermissionState] {
        let logger = Logger(subsystem: "Stage", category: "Permissions")
        var permissionStates: [Permission: PermissionState] = [:]
        for pair in (UserDefaults.standard.string(forKey: Self.permissionsArgument) ?? "").split(separator: " ") {
            let parts = pair.split(separator: "=").map(String.init)
            guard parts.count == 2, let permission = Permission(rawValue: parts[0]), let state = PermissionState(rawValue: parts[1]) else {
                logger.error("Not a permission and a state: \(pair, privacy: .public)")
                continue
            }
            permissionStates[permission] = state
        }
        return permissionStates
    }

    /// A UI test that supplies permission states without a virtual display gets isolated
    /// preferences and simulated replies. No system request or System Settings opens.
    static func walkthrough() -> (preferences: UserDefaults, permissions: PermissionSystem)? {
        let states = initialPermissions()
        guard !states.isEmpty else { return nil }
        let name = (Bundle.main.bundleIdentifier ?? "app") + ".walkthrough"
        guard let store = UserDefaults(suiteName: name) else { exit(EXIT_FAILURE) }
        store.removePersistentDomain(forName: name)
        let system = PermissionSystem(
            state: { states[$0] ?? .allowed }, ask: { _ in }, openSettings: { _ in }, isSettingsOpen: { false }
        )
        return (store, system)
    }

    /// An isolated UI test can open a result without taking a picture of the screen.
    /// A marker alone has no result in an empty library. Give it a window and a white frame.
    static func addMarkedFrame(to library: Library) async throws {
        let seeds = try await library.identifierSeeds()
        guard seeds.frame == 0, seeds.chunk == 0 else { return }
        let date = Date() - 30
        let window = WindowValue(bundleID: "com.example.editor", applicationName: "Editor", title: "Document", displayID: 1, isFront: true)
        let device = try await library.deviceID(identifier: "walkthrough", model: "Test")
        let span = try await library.insert(SpanRecord(
            kind: SpanRecord.windowKind, deviceID: device, startDate: date, endDate: date + 10, resolution: 0,
            value: StateReading.encoded(window), source: "Walkthrough"
        ))
        let width = 640, height = 360
        let path = library.location.chunkRelativePath(id: 1, startDate: date)
        try await library.insert(ChunkRecord(id: 1, relativePath: path, displayID: 1, width: width, height: height, startDate: date))
        let writer = try await ChunkWriter(url: library.location.chunkURL(relativePath: path), width: width, height: height)
        var made: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &made)
        guard status == kCVReturnSuccess, let buffer = made else { throw FrameConverter.Failure.noPixelBuffer(status) }
        CVPixelBufferLockBaseAddress(buffer, [])
        memset(CVPixelBufferGetBaseAddress(buffer), 255, CVPixelBufferGetDataSize(buffer))
        CVPixelBufferUnlockBaseAddress(buffer, [])
        let index = try await writer.append(CVReadOnlyPixelBuffer(unsafeBuffer: buffer))
        try await library.insert(FrameRecord(id: 1, date: date, chunkID: 1, chunkIndex: index, windowSpanID: span))
        let bytes = try await writer.finish()
        try await library.sealChunk(id: 1, frameCount: 1, byteCount: bytes)
        try await library.addMarker(at: date)
    }

    /// How the app reads its permissions on the stage: as the system says, except those
    /// the `permission` command gave a state, so that what the interface shows in each
    /// state can be looked at without changing what the user allowed. The system's
    /// requests and System Settings open on the user's screen; the stage shows neither, and
    /// each is logged instead.
    var permissionSystem: PermissionSystem {
        PermissionSystem(
            state: { [self] in
                if let state = permissionStates[$0] { return state }
                return await $0.readState()
            },
            ask: { [logger] permission in
                logger.error("The stage does not show the system's request for \(permission.rawValue, privacy: .public)")
            },
            openSettings: { [logger] permission in
                logger.error("The stage does not open System Settings for \(permission.rawValue, privacy: .public)")
            },
            isSettingsOpen: PermissionSystem.isSystemSettingsOpen
        )
    }

    private func setPermission(_ arguments: String) -> String {
        let words = arguments.split(separator: " ").map(String.init)
        guard words.count == 2, let permission = Permission(rawValue: words[0]), let state = PermissionState(rawValue: words[1]) else {
            let names = Permission.allCases.map(\.rawValue).joined(separator: ", ")
            return "permission <\(names)> <allowed, limited, refused or notDecided>"
        }
        permissionStates[permission] = state
        actions?.checkPermissions()
        return "ok"
    }

    // MARK: - Commands

    private static let help = """
    display [<width> <height>]  where the stage's display is among the displays, in points: x,y,width,height, for a picture taken from outside the app; with a size, the display takes that size first, as at a change of its resolution
    timeline              open the overlay
    more <title>          run an enabled command from the timeline’s More menu by title
    marker                add a marker, or delete the one under the playhead, as the shortcut does
    settings [pane [row …]]  open Settings, at a pane or at rows of it, by their identifiers, as the menu points at the permissions a source needs
    menu [bar]            open the menu bar item's menu on the stage; `bar` presents it as the menu bar does, under the top left of the first window
    alert <name>          open an alert: pause, offer <bundle identifier of a running app>, excluded <bundle identifier> [unknown] (the offer to delete an excluded app's recordings, on Settings' window; `unknown` asks about recordings of unknown apps too), deletion <problem> … (what a deletion left, by the names of `RecordingsDeletion.Problem`, on Settings' window), or library <full|damaged|notPermitted|other> (the launch's alert, answered without effect)
    recording <on|off>    turn the Recording switch on or off; the stage's recorders read nothing, so nothing is recorded
    source <name> <on|off>  turn a source's switch on or off: audio, screen, windowText, typedText, clipboard, nowPlaying or reportedActivity; nothing is recorded either way
    capture <start|save|full>  have screen capture stand failed as it would: not started, not saving, or the disk full
    sound <save|full|none>  have the sound recorder say that it cannot save, that the disk is full, or that it saves
    apps <excluded|notsuggested|deleting> [<bundle identifier> …]  a list of apps of Settings, or the excluded apps whose recordings show as being deleted: these apps, or none
    model <search|pictures|ranking|transcription> <absent|failed|starting|downloading|paused|cellular|waiting|preparing|installed>  what a model's store says of it; nothing is downloaded or deleted
    readiness <checking|working|missing|done|library>  what Settings reads of the indexes: nothing counted, work left, models missing, nothing left, or the library's own counts
    recent <indexing|pictures|library>  what search reads of the frames of the last minutes: their text waits, only their pictures wait, or the library's own counts
    shortcut <timeline|marker> <other|reset>  gives a global shortcut ⌃⌥J or its default back; a scene that sets one resets it, as the setting is the Debug build's own
    windows               the app's windows on the stage
    inactive              take the key window's look from the app's windows, as when another app is in front
    tree                  the accessibility elements of those windows
    press <name>          press the element with this label, title or identifier
    click <x> <y>         press and release the mouse button at a point
    hover <x> <y>         move over a point
    scroll <dx> <dy> [<x> <y>]  scroll by points: the front window, or the scroll view at a point
    swipe <x1> <y1> <x2> <y2>   one finger on a touch screen, from a point to another; takes a quarter of a second
    tap <x> <y>           one finger on a touch screen, down and up at once, as a remote desktop app taps
    pinch <x> <y> <from> <to>   two fingers on a touch screen around a point, from a distance apart to another
    key <name>            escape, return, tab, space, delete, left, right, up, down or one character; prefix cmd+, shift+, option+, control+
    type <text>           insert text where the insertion point is
    permission <name> <state>  read a permission as allowed, limited, refused or notDecided
                            To show Checking… before the first answer, launch with -stagePermissions "screen=unknown".
    ready                 ok once the app has launched and takes every command; until then, not ready
    quit                  quit the app
    """

    /// The commands answered before the app has launched; every other waits for its actions.
    private static let commandsBeforeLaunch: Set<String> = ["help", "ready", "display", "quit"]

    private func run(_ line: String) -> String {
        let words = line.split(separator: " ", maxSplits: 1).map(String.init)
        let rest = words.count > 1 ? words[1] : ""
        let numbers = rest.split(separator: " ").compactMap { Double($0) }
        if actions == nil, !Self.commandsBeforeLaunch.contains(words.first ?? "") { return "not ready" }
        switch words.first {
        case "help":
            return Self.help
        case "ready":
            return actions == nil ? "not ready" : "ok"
        case "timeline":
            actions?.openTimeline()
        case "marker":
            actions?.toggleMarker()
        case "settings":
            let names = rest.split(separator: " ").map(String.init)
            guard let pane = names.first else {
                actions?.openSettings(nil)
                break
            }
            guard let page = SettingsPage.ID(rawValue: pane) else { return "no pane named \(pane)" }
            actions?.openSettings(SettingsDestination(page, rows: Array(names.dropFirst())))
        case "alert":
            return actions?.openAlert(rest) ?? "no app"
        case "menu":
            guard let menu = actions?.statusMenu() else { return "no menu" }
            if rest == "bar" { return openFromMenuBar(menu) }
            guard let point = screenPoint(StageDisplay.size.width - 420, 40) else { return "no menu" }
            // The menu's loop runs until the menu closes; the answer does not wait for it.
            later { menu.popUp(positioning: nil, at: point, in: nil) }
        case "inactive":
            return takeKeyAppearance()
        case "windows":
            return windows.map { window in
                let responder = window.firstResponder.map { " first responder \(type(of: $0))" } ?? ""
                return "\(window.className) \(describe(window.frame)) \(window.title)\(responder)"
            }.joined(separator: "\n")
        case "tree":
            var lines: [String] = []
            for window in windows { list(window, depth: 0, into: &lines) }
            return lines.joined(separator: "\n")
        case "more":
            // A popup on an inactive display can close when the user switches
            // apps. Use the same menu without requiring it to stay on screen.
            guard let timeline = windows.compactMap({ $0.contentViewController as? TimelineViewController }).first else { return "no timeline" }
            let menu = timeline.moreMenu()
            guard let index = menu.items.firstIndex(where: { !$0.isHidden && $0.isEnabled && Self.isNamed($0.title, rest) }) else {
                return "no available command named \(rest)"
            }
            menu.performActionForItem(at: index)
        case "press":
            for window in windows {
                // An alert's buttons are not among its window's accessibility children.
                if let button = window.contentView.flatMap({ button(titled: rest, in: $0) }) {
                    later {
                        button.performClick(nil)
                        // A modal session that a button stopped ends at the next event; a
                        // click on the stage is no event, so one is posted.
                        if let event = NSEvent.otherEvent(
                            with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0
                        ) { NSApp.postEvent(event, atStart: false) }
                    }
                    return "ok"
                }
                if let element = find(rest, in: window, depth: 0) {
                    // A control is clicked as a whole, in a later turn: one that opens a menu
                    // returns only when the menu closes.
                    if let control = ((element as? NSCell)?.controlView ?? element as? NSView) as? NSControl {
                        later { control.performClick(nil) }
                        return "ok"
                    }
                    if element.accessibilityPerformPress() { return "ok" }
                    let frame = element.accessibilityFrame()
                    return click(at: NSPoint(x: frame.midX, y: frame.midY))
                }
            }
            return "no element named \(rest)"
        case "click":
            guard numbers.count == 2, let point = screenPoint(numbers[0], numbers[1]) else { return "click <x> <y>" }
            return click(at: point)
        case "hover":
            guard numbers.count == 2, let point = screenPoint(numbers[0], numbers[1]) else { return "hover <x> <y>" }
            return hover(at: point)
        case "scroll":
            guard numbers.count == 2 || numbers.count == 4,
                  let source = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: Int32(numbers[1]), wheel2: Int32(numbers[0]), wheel3: 0),
                  let event = NSEvent(cgEvent: source)
            else { return "scroll <dx> <dy> [<x> <y>]" }
            if numbers.count == 4 {
                // The event's own place is the pointer's, so the scroll view is found by the point given.
                guard let point = screenPoint(numbers[2], numbers[3]), let window = window(at: point),
                      let view = window.contentView?.superview?.hitTest(window.convertPoint(fromScreen: point)),
                      let scrollView = view as? NSScrollView ?? view.enclosingScrollView else { return "no scroll view there" }
                scrollView.scrollWheel(with: event)
            } else {
                guard let window = keyWindow else { return "no window open" }
                window.sendEvent(event)
            }
        case "swipe":
            guard numbers.count == 4, let start = screenPoint(numbers[0], numbers[1]), let end = screenPoint(numbers[2], numbers[3]) else { return "swipe <x1> <y1> <x2> <y2>" }
            guard let window = window(at: start) else { return "no window there" }
            return StageTouch.swipe(in: window, from: window.convertPoint(fromScreen: start), to: window.convertPoint(fromScreen: end))
        case "qtap", "qhold", "qup", "qlost":
            guard numbers.count >= 2, let point = screenPoint(numbers[0], numbers[1]) else { return "\(words.first ?? "") <x> <y> [<seconds>]" }
            guard let window = window(at: point) else { return "no window there" }
            let local = window.convertPoint(fromScreen: point)
            switch words.first {
            case "qhold": return StageQueueTouch.hold(in: window, at: local)
            case "qup": return StageQueueTouch.up(in: window, at: local)
            case "qlost": return StageQueueTouch.lost(in: window, at: local)
            default: return StageQueueTouch.tap(in: window, at: local, for: numbers.count == 3 ? numbers[2] : 0)
            }
        case "qswipe", "qtwo":
            guard numbers.count >= 4, let first = screenPoint(numbers[0], numbers[1]), let second = screenPoint(numbers[2], numbers[3]) else { return "\(words.first ?? "") <x1> <y1> <x2> <y2> [<seconds>]" }
            guard let window = window(at: first) else { return "no window there" }
            let a = window.convertPoint(fromScreen: first), b = window.convertPoint(fromScreen: second)
            return words.first == "qtwo" ? StageQueueTouch.two(in: window, at: a, and: b) : StageQueueTouch.swipe(in: window, from: a, to: b, seconds: numbers.count == 5 ? numbers[4] : 0.6)
        case "tap":
            guard numbers.count == 2 || numbers.count == 3, let point = screenPoint(numbers[0], numbers[1]) else { return "tap <x> <y> [<seconds>]" }
            guard let window = window(at: point) else { return "no window there" }
            return StageTouch.tap(in: window, at: window.convertPoint(fromScreen: point), for: numbers.count == 3 ? numbers[2] : 0)
        case "pinch":
            guard numbers.count == 4, let center = screenPoint(numbers[0], numbers[1]) else { return "pinch <x> <y> <from> <to>" }
            guard let window = window(at: center) else { return "no window there" }
            return StageTouch.pinch(in: window, around: window.convertPoint(fromScreen: center), from: numbers[2], to: numbers[3])
        case "key":
            return key(rest)
        case "type":
            guard let text = keyWindow?.firstResponder as? NSTextView else { return "no insertion point" }
            text.insertText(rest, replacementRange: text.selectedRange())
        case "display":
            if !numbers.isEmpty {
                guard numbers.count == 2, display.resize(to: CGSize(width: numbers[0], height: numbers[1])) else {
                    return "display [<width> <height>], at most \(Int(StageDisplay.size.width)) by \(Int(StageDisplay.size.height))"
                }
            }
            let bounds = CGDisplayBounds(display.id)
            return [bounds.minX, bounds.minY, bounds.width, bounds.height].map { String(Int($0)) }.joined(separator: ",")
        case "permission":
            return setPermission(rest)
        case "apps":
            let words = rest.split(separator: " ").map(String.init)
            guard let list = words.first, actions?.setApps(list, Set(words.dropFirst())) == true else { return "apps <excluded|notsuggested|deleting> [<bundle identifier> …]" }
            return "ok"
        case "model":
            let words = rest.split(separator: " ").map(String.init)
            guard words.count == 2, actions?.setModel(words[0], words[1]) == true else {
                return "model <search|pictures|ranking|transcription> <absent|failed|starting|downloading|paused|cellular|waiting|preparing|installed>"
            }
            return "ok"
        case "shortcut":
            let words = rest.split(separator: " ").map(String.init)
            guard words.count == 2, actions?.setShortcut(words[0], words[1]) == true else { return "shortcut <timeline|marker> <other|reset>" }
            return "ok"
        case "recording":
            switch rest.trimmingCharacters(in: .whitespaces) {
            case "on": actions?.setRecording(true)
            case "off": actions?.setRecording(false)
            default: return "recording <on|off>"
            }
        case "source":
            let words = rest.split(separator: " ").map(String.init)
            guard words.count == 2, ["on", "off"].contains(words[1]), actions?.setSource(words[0], words[1] == "on") == true else {
                return "source <audio|screen|windowText|typedText|clipboard|nowPlaying|reportedActivity> <on|off>"
            }
            return "ok"
        case "capture":
            guard actions?.setCaptureFailure(rest.trimmingCharacters(in: .whitespaces)) == true else { return "capture <start|save|full>" }
            return "ok"
        case "sound":
            guard actions?.setSoundFailure(rest.trimmingCharacters(in: .whitespaces)) == true else { return "sound <save|full|none>" }
            return "ok"
        case "readiness":
            guard actions?.setReadiness(rest.trimmingCharacters(in: .whitespaces)) == true else { return "readiness <checking|working|missing|done|library>" }
            return "ok"
        case "recent":
            guard actions?.setRecentIndexing(rest.trimmingCharacters(in: .whitespaces)) == true else { return "recent <indexing|pictures|library>" }
            return "ok"
        case "quit":
            // While a menu is open the main queue waits; the main run loop does not.
            CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) { MainActor.assumeIsolated { LaunchOwnerWatch.quit() } }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        default:
            return "unknown command; try help"
        }
        return "ok"
    }

    private func describe(_ frame: NSRect) -> String {
        // An element that is not on screen, such as one of VisionKit's in the frame view, has
        // the null rectangle, whose origin is infinite.
        guard frame.origin.x.isFinite, frame.origin.y.isFinite, frame.size.width.isFinite, frame.size.height.isFinite else { return "no frame" }
        guard let screen = screen?.frame else { return "\(frame)" }
        return "\(Int(frame.minX - screen.minX)),\(Int(screen.maxY - frame.maxY)),\(Int(frame.width)),\(Int(frame.height))"
    }

    // MARK: - The pointer

    private func mouseEvent(_ type: NSEvent.EventType, at point: NSPoint, in window: NSWindow) -> NSEvent? {
        NSEvent.mouseEvent(
            with: type, location: window.convertPoint(fromScreen: point), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: type == .mouseMoved ? 0 : 1, pressure: type == .leftMouseDown ? 1 : 0
        )
    }

    private func click(at point: NSPoint) -> String {
        guard let window = window(at: point), let down = mouseEvent(.leftMouseDown, at: point, in: window), let up = mouseEvent(.leftMouseUp, at: point, in: window) else {
            return "no window there"
        }
        // A control follows the button in a loop of its own, which reads the release from
        // the queue.
        NSApp.postEvent(down, atStart: false)
        NSApp.postEvent(up, atStart: false)
        return "ok"
    }

    /// Tells the tracking areas under `point` that the pointer came in, and those it was in
    /// before that it left, as the window server does when the pointer moves.
    private func hover(at point: NSPoint) -> String {
        guard let window = window(at: point) else { return "no window there" }
        // A menu's glass is a window of its own. The views and their tracking areas
        // belong to the menu window, which can be absent from the list of visible windows.
        let menuWindow = isMenuOpen ? actions?.statusMenu().items.compactMap { $0.view?.window }.first : nil
        let host = menuWindow ?? window
        let location = host.convertPoint(fromScreen: point)
        var inside: [(area: NSTrackingArea, window: NSWindow)] = []
        func visit(_ view: NSView) {
            guard !view.isHidden else { return }
            for area in view.trackingAreas {
                let rect = view.convert(area.options.contains(.inVisibleRect) ? view.visibleRect : area.rect, to: nil)
                if rect.contains(location) { inside.append((area, host)) }
            }
            view.subviews.forEach(visit)
        }
        if let root = host.contentView?.superview ?? host.contentView { visit(root) }
        for old in hovered where !inside.contains(where: { $0.area === old.area }) {
            send(.mouseExited, for: old.area, in: old.window, at: old.window.convertPoint(fromScreen: point))
        }
        for new in inside where !hovered.contains(where: { $0.area === new.area }) {
            send(.mouseEntered, for: new.area, in: host, at: location)
        }
        hovered = inside
        if let moved = mouseEvent(.mouseMoved, at: point, in: window) {
            // An open menu reads moves from the queue; a window takes them directly.
            if isMenuOpen { NSApp.postEvent(moved, atStart: false) } else { window.sendEvent(moved) }
        }
        return "over \(inside.count) tracking areas"
    }

    private func send(_ type: NSEvent.EventType, for area: NSTrackingArea, in window: NSWindow, at location: NSPoint) {
        typealias Number = @convention(c) (AnyObject, Selector, AnyObject) -> Int
        let selector = NSSelectorFromString("_trackingAreaIDForTrackingArea:")
        guard window.responds(to: selector) else { return logger.fault("-[NSWindow _trackingAreaIDForTrackingArea:] is missing: the stage cannot hover") }
        let number = unsafeBitCast(window.method(for: selector), to: Number.self)(window, selector, area)
        guard let event = NSEvent.enterExitEvent(
            with: type, location: location, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: window.windowNumber, context: nil, eventNumber: 0, trackingNumber: number, userData: nil
        ) else { return }
        NSApp.sendEvent(event)
    }

    // MARK: - The keyboard

    private static let keys: [String: (code: UInt16, characters: String)] = [
        "escape": (53, "\u{1B}"), "return": (36, "\r"), "tab": (48, "\t"), "space": (49, " "), "delete": (51, "\u{7F}"),
        "left": (123, "\u{F702}"), "right": (124, "\u{F703}"), "down": (125, "\u{F701}"), "up": (126, "\u{F700}"),
    ]
    /// The key codes of the characters on the ANSI keyboard, which shortcuts are matched by.
    private static let characterKeyCodes: [Character: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15, "y": 16, "t": 17,
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33,
        "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41, "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50,
    ]

    private func key(_ name: String) -> String {
        var parts = name.split(separator: "+").map(String.init)
        guard let last = parts.popLast() else { return "key <name>" }
        var flags: NSEvent.ModifierFlags = []
        for part in parts {
            switch part {
            case "cmd": flags.insert(.command)
            case "shift": flags.insert(.shift)
            case "option": flags.insert(.option)
            case "control": flags.insert(.control)
            default: return "unknown modifier \(part)"
            }
        }
        let key = Self.keys[last] ?? last.first.flatMap { character in last.count == 1 ? Self.characterKeyCodes[character].map { ($0, last) } : nil }
        guard let key else { return "unknown key \(last)" }
        if key.code >= 123 { flags.insert([.function, .numericPad]) }
        guard let window = isMenuOpen ? NSApp.windows.first(where: \.isVisible) : keyWindow else { return "no window takes keys" }
        func event(_ type: NSEvent.EventType) -> NSEvent? {
            NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: key.characters, charactersIgnoringModifiers: key.characters, isARepeat: false, keyCode: key.code
            )
        }
        guard let down = event(.keyDown), let up = event(.keyUp) else { return "no event" }
        if isMenuOpen {
            NSApp.postEvent(down, atStart: false)
            NSApp.postEvent(up, atStart: false)
        } else if !(flags.contains(.command) && window.performKeyEquivalent(with: down)) {
            // The application gives keys to its key window, and on the stage it has none.
            window.sendEvent(down)
            window.sendEvent(up)
        }
        return "ok"
    }

    // MARK: - Accessibility

    /// What an element is called. A control's cell is the element, and the control holds
    /// the label the app gave it, so a cell is asked through its control.
    /// Whether a name shown is the one a script gives, also while the app shows every
    /// string twice (`-NSDoubleLocalizedStrings YES`), so that one script runs in both.
    private static func isNamed(_ name: String, _ wanted: String) -> Bool {
        name == wanted || UserDefaults.standard.bool(forKey: "NSDoubleLocalizedStrings") && name == "\(wanted) \(wanted)"
    }

    private func name(of element: any NSAccessibilityProtocol) -> [String] {
        let named: any NSAccessibilityProtocol = (element as? NSCell)?.controlView ?? element
        var names: [String] = []
        for name in [named.accessibilityLabel(), named.accessibilityTitle(), named.accessibilityIdentifier()] {
            if let name, !name.isEmpty, !names.contains(name) { names.append(name) }
        }
        return names
    }

    private func list(_ element: any NSAccessibilityProtocol, depth: Int, into lines: inout [String]) {
        guard depth < 40, lines.count < 2000 else { return }
        let role = element.accessibilityRole()?.rawValue ?? "-"
        let value = (element.accessibilityValue() as? any CustomStringConvertible).map { String($0.description.prefix(60)) }
        lines.append(String(repeating: "  ", count: depth) + ([role] + name(of: element).map { "\"\($0)\"" } + [value.map { "= \($0)" }, describe(element.accessibilityFrame())].compactMap { $0 }).joined(separator: " "))
        for child in element.accessibilityChildren() ?? [] {
            if let child = child as? any NSAccessibilityProtocol { list(child, depth: depth + 1, into: &lines) }
        }
    }

    private func button(titled title: String, in view: NSView) -> NSButton? {
        if let button = view as? NSButton, button.title == title, !button.isHidden { return button }
        return view.subviews.lazy.compactMap { self.button(titled: title, in: $0) }.first
    }

    private func find(_ wanted: String, in element: any NSAccessibilityProtocol, depth: Int) -> (any NSAccessibilityProtocol)? {
        guard depth < 40 else { return nil }
        if name(of: element).contains(where: { Self.isNamed($0, wanted) }), !(element is NSWindow) { return element }
        for child in element.accessibilityChildren() ?? [] {
            if let child = child as? any NSAccessibilityProtocol, let found = find(wanted, in: child, depth: depth + 1) { return found }
        }
        return nil
    }

    // MARK: - The socket

    /// Opens a menu the way the menu bar opens a status item's menu. AppKit presents such a
    /// menu differently from one opened with `popUp(positioning:at:in:)`: it has the menu
    /// bar's material, and with that its own colour for the highlighted item. The status
    /// item itself is on another display, so the menu is anchored in the stage's first window.
    /// The method is not in the SDK's headers.
    private func openFromMenuBar(_ menu: NSMenu) -> String {
        let selector = NSSelectorFromString("_popUpMenuRelativeToRect:inView:preferredEdge:flags:options:")
        guard let view = windows.first?.contentView else { return "no window to open the menu in; open one first" }
        guard let implementation = menu.perform(NSSelectorFromString("_menuImpl"))?.takeUnretainedValue(),
              let method = class_getInstanceMethod(type(of: implementation), selector) else { return "AppKit's menu has changed; `menu bar` cannot open it" }
        typealias PopUp = @convention(c) (AnyObject, Selector, CGRect, AnyObject?, UInt, UInt, AnyObject?) -> Void
        let popUp = unsafeBitCast(method_getImplementation(method), to: PopUp.self)
        let anchor = CGRect(x: 40, y: view.bounds.maxY - 40, width: 30, height: 24)
        // Flags 3 are what the menu bar passes. The menu's loop runs until the menu closes.
        later { popUp(implementation, selector, anchor, view, NSRectEdge.minY.rawValue, 3, nil) }
        return "ok"
    }

    /// Runs `work` on the main thread in a later turn of its run loop, also while a menu or
    /// a modal window runs the loop.
    func later(_ work: @escaping () -> Void) {
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) { MainActor.assumeIsolated(work) }
        CFRunLoopWakeUp(CFRunLoopGetMain())
    }

    private nonisolated final class Answer: @unchecked Sendable {
        var text = ""
    }

    /// Runs a command on the main thread and waits for its answer; called on the socket's thread.
    private nonisolated func answer(_ line: String) -> String {
        let answer = Answer()
        let done = DispatchSemaphore(value: 0)
        CFRunLoopPerformBlock(CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue) {
            MainActor.assumeIsolated { answer.text = self.run(line) }
            done.signal()
        }
        CFRunLoopWakeUp(CFRunLoopGetMain())
        done.wait()
        return answer.text
    }

    /// Takes connections one at a time; each gives lines and gets an answer to each.
    private nonisolated static func serve(_ listener: Int32, answer: (String) -> String) {
        while true {
            let connection = accept(listener, nil, nil)
            guard connection >= 0 else { continue }
            var pending = Data()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = read(connection, &buffer, buffer.count)
                guard count > 0 else { break }
                pending.append(buffer, count: count)
                while let newline = pending.firstIndex(of: 0x0A) {
                    let line = String(decoding: pending[pending.startIndex..<newline], as: UTF8.self).trimmingCharacters(in: .whitespaces)
                    pending.removeSubrange(pending.startIndex...newline)
                    if !line.isEmpty { UnixSocket.write(Data((answer(line) + "\n").utf8), to: connection) }
                }
            }
            close(connection)
        }
    }
}
#endif
