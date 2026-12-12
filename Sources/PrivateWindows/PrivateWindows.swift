import AppKit
import OSLog
import Synchronization

extension Notification.Name {
    /// Posted by `AppServices` when whether the user lets the app control a covered browser
    /// changed (`PrivateWindows.coveredBrowsers`).
    static let privateBrowsersDidChange = Notification.Name("PrivateWindows.privateBrowsersDidChange")
}

/// Which browser windows are private: the one place every part of the app that records a
/// window's content asks. Safe to call from any thread.
///
/// Only a browser that declares the mode of its windows is covered (`PrivateBrowser`), and
/// only while the user lets the app control it: the browser is asked for the frames of its
/// normal windows and of all its windows (`BrowserScripting`), and each window of the window
/// server is matched to them by its frame. A window is normal when every window the browser
/// gives at its frame is normal, and as many as the window server has there; private when
/// none is; and it cannot be judged when both are there, when the counts differ, or when it
/// moved while the browser answered. A browser's window that matches none of its windows (a
/// menu, a pop-up, a bar) is private while the browser has a private window open. A window's
/// mode cannot change during its life, so a window found normal or private keeps that
/// judgment until it closes, and the browser is asked again only when a window it has not
/// judged appears.
///
/// What cannot be judged is left out: a window not yet judged, a browser that does not
/// answer. A browser the user does not let the app control is not covered: its windows are
/// recorded like any other app's.
nonisolated final class PrivateWindows: Sendable {
    /// A window as a list of windows gives it.
    struct Window: Sendable, Equatable {
        /// The window server's number of the window.
        var id: CGWindowID
        var processID: pid_t
        var bundleID: String
    }

    /// A window as the window server lists it.
    struct ServerWindow: Sendable, Equatable {
        var id: CGWindowID
        var frame: CGRect
    }

    /// What is read of the Mac. The app runs with `real`; a test gives its own.
    struct Sources: Sendable {
        /// The covered browser installed under a bundle identifier; `nil` for another app.
        var browser: @Sendable (_ bundleID: String) -> PrivateBrowser?
        /// The bundle identifiers of the apps installed that open web addresses.
        var webBrowsers: @Sendable () -> [String]
        /// The running processes of these apps, with their bundle identifiers.
        var processes: @Sendable (_ bundleIDs: Set<String>) -> [pid_t: String]
        /// Every window of a process that the window server lists, on every display and
        /// minimized ones too.
        var windows: @Sendable (pid_t) -> [ServerWindow]
        /// What a browser's process says of its windows.
        var scriptedWindows: @Sendable (pid_t) -> Result<BrowserScripting.Windows, BrowserScripting.Failure>
        /// Whether the user lets the app control a running process, read without asking.
        var control: @Sendable (pid_t) -> PermissionState
        /// Which of these windows still exist.
        var existingWindows: @Sendable ([CGWindowID]) -> Set<CGWindowID>
    }

    enum Judgment: Equatable {
        case normal
        case `private`
        /// The window may be private.
        case unknown
    }

    /// What a browser's process said at the last time it was asked.
    private struct Answer {
        /// The windows of the process then.
        var windows: Set<CGWindowID>
        /// The windows that could not be judged by their frames.
        var unmatched: Set<CGWindowID>
        var hasPrivateWindow: Bool
        /// When the process was asked: an answer to a later question replaces it, never one
        /// to an earlier.
        var time: ContinuousClock.Instant
    }

    private struct State {
        /// Every app asked about, by bundle identifier: the browser, or `nil` for any other app.
        var browsers: [String: PrivateBrowser?] = [:]
        var isOn = true
        /// The judgment of each window found normal or private, until it closes.
        var verdicts: [CGWindowID: Judgment] = [:]
        var answers: [pid_t: Answer] = [:]
        /// When a process last failed to answer.
        var failures: [pid_t: ContinuousClock.Instant] = [:]
        /// The processes that the user does not let the app control, as they said, and when.
        var notAllowed: [pid_t: (state: PermissionState, time: ContinuousClock.Instant)] = [:]
        /// Whether the user lets the app control each browser, as the browser last said.
        var control: [String: PermissionState] = [:]
        /// The processes for which the system's request was asked for.
        var requested: Set<pid_t> = []
        /// The processes being asked now: one question to a process at a time.
        var asking: Set<pid_t> = []
        var lastVerdictCheck: ContinuousClock.Instant?
        /// Called when a browser runs whose control the user has not decided.
        var onControlNotDecided: (@Sendable (pid_t) -> Void)?
        /// Called when whether the user lets the app control a browser changed.
        var onControlChange: (@Sendable () -> Void)?
    }

    private let sources: Sources
    /// How long an answer holds for the question whether a browser has a private window, and
    /// how long a window that could not be judged waits to be judged again.
    private let lookInterval: Duration
    /// How long a browser that the user does not let the app control waits to be asked again.
    static let controlInterval: Duration = .seconds(60)
    private let state = Mutex(State())
    private let clock = ContinuousClock()
    private let logger = Logger(subsystem: "PrivateWindows", category: "PrivateWindows")

    init(sources: Sources, lookInterval: Duration = .seconds(1)) {
        self.sources = sources
        self.lookInterval = lookInterval
    }

    /// Whether private windows are left out of recording: the user's setting. While off, no
    /// window is private, so every source records private windows like any other, and no
    /// browser is asked anything.
    var isOn: Bool {
        get { state.withLock { $0.isOn } }
        set {
            state.withLock {
                $0.isOn = newValue
                $0.verdicts = [:]
                $0.answers = [:]
                $0.failures = [:]
            }
        }
    }

    /// What is called when a covered browser runs whose control the user has not decided: the
    /// system's request is then shown (`BrowserScripting.askToControl`), once a process.
    func onControlNotDecided(_ action: @escaping @Sendable (pid_t) -> Void) {
        state.withLock { $0.onControlNotDecided = action }
    }

    /// What is called when whether the user lets the app control a browser changed.
    func onControlChange(_ action: @escaping @Sendable () -> Void) {
        state.withLock { $0.onControlChange = action }
    }

    /// Forgets what the browsers said of their control, so that each is asked again at once:
    /// after the system's request was answered, or whenever the user may have changed it in
    /// System Settings (`PermissionMonitor` checks the permissions).
    func controlMayHaveChanged() {
        state.withLock { $0.notAllowed = [:] }
    }

    /// Reads again, without asking the user, whether the user lets the app control each
    /// running covered browser, as the user may have changed it in System Settings. A browser
    /// no longer allowed is no longer covered; one allowed now is asked at once.
    func controlMayHaveChangedInSettings() {
        guard isOn else { return }
        let covered = sources.webBrowsers().filter { browser($0) != nil }
        var changed = false
        for (processID, bundleID) in sources.processes(Set(covered)) {
            let control = sources.control(processID)
            // Not decided yet: the next question asks the user, once, as it does at first.
            guard control != .notDecided else { continue }
            let time = clock.now
            changed = state.withLock { state in
                if control == .allowed {
                    state.notAllowed[processID] = nil
                } else {
                    state.notAllowed[processID] = (control, time)
                    state.answers[processID] = nil
                }
                return state.control.updateValue(control, forKey: bundleID) != control
            } || changed
        }
        if changed { state.withLock(\.onControlChange)?() }
    }

    /// Forgets what a process said when it ends, so that a later process given the same
    /// number starts with nothing known.
    func processDidEnd(_ processID: pid_t) {
        state.withLock { state in
            state.asking.remove(processID)
            state.answers[processID] = nil
            state.failures[processID] = nil
            state.notAllowed[processID] = nil
            state.requested.remove(processID)
        }
    }

    // MARK: The browsers

    /// The covered browser of a bundle identifier, read from its bundle the first time any
    /// window of the app is asked about, and again after `appDidLaunch`; `nil` for another app.
    func browser(_ bundleID: String) -> PrivateBrowser? {
        if let known = state.withLock({ $0.browsers[bundleID] }) { return known }
        let browser = sources.browser(bundleID)
        state.withLock { $0.browsers[bundleID] = .some(browser) }
        return browser
    }

    /// Reads the bundles of every browser installed now, so that the first frame does not
    /// wait for them.
    func prepare() {
        for bundleID in sources.webBrowsers() where browser(bundleID) == nil {
            logger.info("\(bundleID, privacy: .public) opens web addresses and does not declare the mode of its windows; its private windows are not told apart")
        }
    }

    /// The covered browsers installed, by name, each with whether the user lets the app
    /// control it, as it last said; `nil` for one that has not run since the app started.
    var coveredBrowsers: [(browser: PrivateBrowser, control: PermissionState?)] {
        let browsers = sources.webBrowsers().compactMap(browser).sorted { $0.name < $1.name }
        let control = state.withLock { $0.control }
        return browsers.map { ($0, control[$0.bundleID]) }
    }

    /// Reads an app's bundle again when it launches: it may be a browser that was installed
    /// or updated since. What was read before holds until then.
    func appDidLaunch(_ bundleID: String) {
        let browser = sources.browser(bundleID)
        state.withLock { $0.browsers[bundleID] = .some(browser) }
    }

    // MARK: Windows

    /// Whether each window of a list is private, by window number: `nil` when it is a window
    /// of a covered browser that cannot be judged. Windows of other apps are not in it.
    func privacy(of windows: [Window]) -> [CGWindowID: Bool?] {
        judgments(of: windows).mapValues { judgment in
            switch judgment {
            case .private: true
            case .normal: false
            case .unknown: nil
            }
        }
    }

    /// The windows among `windows` whose content is left out: the private ones and those
    /// that may be.
    func leftOut(of windows: [Window]) -> Set<CGWindowID> {
        Set(judgments(of: windows).filter { $0.value != .normal }.keys)
    }

    /// Whether what a window shows is left out: it is private, or may be. Without the
    /// window's number (an element in no window, such as the menu bar's), whether the browser
    /// has a private window open, or may have, tells.
    func leavesOut(processID: pid_t, bundleID: String, windowID: CGWindowID?) -> Bool {
        guard isOn, browser(bundleID) != nil, !isNotAllowed(processID) else { return false }
        guard let windowID else { return hasPrivateWindow(processID: processID, bundleID: bundleID) != false }
        return judgments(of: [Window(id: windowID, processID: processID, bundleID: bundleID)])[windowID] != .normal
    }

    private func isNotAllowed(_ processID: pid_t) -> Bool {
        let now = clock.now
        return state.withLock { state in
            guard let notAllowed = state.notAllowed[processID] else { return false }
            return now - notAllowed.time < Self.controlInterval
        }
    }

    /// The judgment of each window of a covered browser among `windows`.
    private func judgments(of windows: [Window]) -> [CGWindowID: Judgment] {
        guard isOn else { return [:] }
        var judgments: [CGWindowID: Judgment] = [:]
        let byProcess = Dictionary(grouping: windows.filter { browser($0.bundleID) != nil }, by: \.processID)
        for (processID, ofProcess) in byProcess where !isNotAllowed(processID) {
            let ids = Set(ofProcess.map(\.id))
            let now = clock.now
            let needsAnswer = state.withLock { state -> Bool in
                let unjudged = ids.filter { state.verdicts[$0] == nil }
                guard !unjudged.isEmpty else { return false }
                guard let answer = state.answers[processID] else { return true }
                // A window that appeared since is judged by a new answer; one that could not
                // be judged, again after a while.
                return !unjudged.isSubset(of: answer.windows)
                    || (!unjudged.isDisjoint(with: answer.unmatched) && now - answer.time >= lookInterval)
            }
            if needsAnswer { ask(processID, bundleID: ofProcess[0].bundleID) }
            if isNotAllowed(processID) { continue }
            state.withLock { state in
                let answer = state.answers[processID]
                for id in ids {
                    if let verdict = state.verdicts[id] {
                        judgments[id] = verdict
                    } else if let answer, answer.windows.contains(id), !answer.unmatched.contains(id) {
                        // A window of the browser's that is none of its windows.
                        judgments[id] = answer.hasPrivateWindow ? .private : .normal
                    } else {
                        judgments[id] = .unknown
                    }
                }
            }
        }
        forgetClosedWindows(listed: Set(windows.map(\.id)))
        return judgments
    }

    /// Asks a browser's process for its windows and judges every window of the process by
    /// them, unless it failed to answer a moment ago or is being asked now; meanwhile what it
    /// has not judged is unknown.
    private func ask(_ processID: pid_t, bundleID: String) {
        let time = clock.now
        let asks = state.withLock { state in
            guard state.failures[processID].map({ time - $0 >= lookInterval }) ?? true else { return false }
            return state.asking.insert(processID).inserted
        }
        guard asks else { return }
        defer { state.withLock { _ = $0.asking.remove(processID) } }
        let before = sources.windows(processID)
        let answer = sources.scriptedWindows(processID)
        let after = sources.windows(processID)
        switch answer {
        case .failure(.notAllowed(let control)):
            let (notDecided, changed) = state.withLock { state -> ((@Sendable (pid_t) -> Void)?, (@Sendable () -> Void)?) in
                guard state.asking.contains(processID) else { return (nil, nil) }
                state.notAllowed[processID] = (control, time)
                state.answers[processID] = nil
                let changed = state.control.updateValue(control, forKey: bundleID) != control
                let notDecided = control == .notDecided && state.requested.insert(processID).inserted ? state.onControlNotDecided : nil
                return (notDecided, changed ? state.onControlChange : nil)
            }
            changed?()
            notDecided?(processID)
        case .failure(.noAnswer):
            logger.error("\(bundleID, privacy: .public) did not answer for its windows; they are left out")
            state.withLock { state in
                state.failures[processID] = time
                state.answers[processID] = nil
            }
        case .success(let scripted):
            let judged = Self.judge(after, before: before, scripted: scripted)
            let changed = state.withLock { state -> (@Sendable () -> Void)? in
                // The process ended while it was asked: what it said is of no window now.
                guard state.asking.contains(processID) else { return nil }
                state.failures[processID] = nil
                state.notAllowed[processID] = nil
                // A window's mode cannot change: a judgment from any answer holds.
                state.verdicts.merge(judged.verdicts) { old, _ in old }
                // The windows of the answer are those listed before the question: one that
                // opened while the browser answered makes the answer out of date.
                if state.answers[processID].map({ $0.time <= time }) ?? true {
                    state.answers[processID] = Answer(
                        windows: Set(before.map(\.id)), unmatched: judged.unmatched, hasPrivateWindow: scripted.hasPrivateWindow, time: time
                    )
                }
                return state.control.updateValue(.allowed, forKey: bundleID) != .allowed ? state.onControlChange : nil
            }
            changed?()
        }
    }

    /// Judges a process's windows, as the window server lists them after the browser
    /// answered, by the frames the browser gave. Only a frame that holds the same windows in
    /// the lists before and after the answer is judged: a window that moved, opened or closed
    /// meanwhile may have been anywhere when the browser answered.
    static func judge(_ windows: [ServerWindow], before: [ServerWindow], scripted: BrowserScripting.Windows)
        -> (verdicts: [CGWindowID: Judgment], unmatched: Set<CGWindowID>) {
        func key(_ frame: CGRect) -> [Int] { [frame.minX, frame.minY, frame.width, frame.height].map { Int($0.rounded()) } }
        func counts(_ frames: [CGRect]) -> [[Int]: Int] { frames.reduce(into: [:]) { $0[key($1), default: 0] += 1 } }
        func members(_ list: [ServerWindow]) -> [[Int]: Set<CGWindowID>] { list.reduce(into: [:]) { $0[key($1.frame), default: []].insert($1.id) } }
        let normal = counts(scripted.normal), all = counts(scripted.all), listed = counts(windows.map(\.frame))
        let membersBefore = members(before), membersAfter = members(windows)
        var verdicts: [CGWindowID: Judgment] = [:]
        // A window that closed while the browser answered is not in its answer.
        var unmatched = Set(before.map(\.id)).subtracting(windows.map(\.id))
        for window in windows {
            let frame = key(window.frame)
            let total = all[frame] ?? 0
            guard membersBefore[frame] == membersAfter[frame] else {
                unmatched.insert(window.id)
                continue
            }
            // None of the browser's windows: a menu, a pop-up, a bar.
            guard total > 0 else { continue }
            guard listed[frame] == total else {
                unmatched.insert(window.id)
                continue
            }
            switch normal[frame] ?? 0 {
            case total: verdicts[window.id] = .normal
            case 0: verdicts[window.id] = .private
            default: unmatched.insert(window.id)
            }
        }
        return (verdicts, unmatched)
    }

    /// Forgets, every 10 seconds, the judgments of windows that closed.
    private func forgetClosedWindows(listed: Set<CGWindowID>) {
        let now = clock.now
        let toCheck = state.withLock { state -> [CGWindowID] in
            guard state.lastVerdictCheck.map({ now - $0 >= .seconds(10) }) ?? true else { return [] }
            state.lastVerdictCheck = now
            return state.verdicts.keys.filter { !listed.contains($0) }
        }
        guard !toCheck.isEmpty else { return }
        let existing = sources.existingWindows(toCheck)
        state.withLock { state in
            for id in toCheck where !existing.contains(id) { state.verdicts[id] = nil }
        }
    }

    // MARK: Browsers with a private window

    /// The running covered browsers that have a private window open, or of which it cannot be
    /// told.
    func browsersLeftOut() -> Set<String> {
        guard isOn else { return [] }
        let covered = sources.webBrowsers().filter { browser($0) != nil }
        let processes = sources.processes(Set(covered))
        forgetEndedProcesses(running: Set(processes.keys))
        return Set(processes.filter { hasPrivateWindow(processID: $0.key, bundleID: $0.value) != false }.values)
    }

    /// Whether a browser has a private window open, on any display or minimized: `nil` when
    /// it cannot be told. A browser that is not covered has none.
    func hasPrivateWindow(bundleID: String) -> Bool? {
        guard isOn, browser(bundleID) != nil else { return false }
        var result: Bool? = false
        for processID in sources.processes([bundleID]).keys {
            switch hasPrivateWindow(processID: processID, bundleID: bundleID) {
            case true?: return true
            case nil: result = nil
            case false?: break
            }
        }
        return result
    }

    /// The last answer while the process's windows are the same as then; once they changed,
    /// a new answer, asked at most once a `lookInterval`, and unknown until it comes.
    private func hasPrivateWindow(processID: pid_t, bundleID: String) -> Bool? {
        guard !isNotAllowed(processID) else { return false }
        let windows = Set(sources.windows(processID).map(\.id))
        let now = clock.now
        let current = state.withLock { state -> Bool?? in
            guard let answer = state.answers[processID] else { return .none }
            if answer.windows == windows { return .some(answer.hasPrivateWindow) }
            return now - answer.time < lookInterval ? .some(nil) : .none
        }
        if let current { return current }
        ask(processID, bundleID: bundleID)
        if isNotAllowed(processID) { return false }
        return state.withLock { state in
            state.answers[processID].flatMap { $0.windows == windows || $0.time >= now ? $0.hasPrivateWindow : nil }
        }
    }

    private func forgetEndedProcesses(running: Set<pid_t>) {
        let known = state.withLock { Set($0.answers.keys).union($0.failures.keys).union($0.notAllowed.keys).union($0.requested) }
        for processID in known.subtracting(running) { processDidEnd(processID) }
    }
}

nonisolated extension PrivateWindows.Sources {
    /// The browsers as they are installed, and the windows the system lists.
    static let real = Self(
        browser: { bundleID in
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID).flatMap(PrivateBrowser.installed(at:))
        },
        webBrowsers: {
            guard let address = URL(string: "https://example.com") else { return [] }
            return NSWorkspace.shared.urlsForApplications(toOpen: address).compactMap { Bundle(url: $0)?.bundleIdentifier }
        },
        processes: { bundleIDs in
            var processes: [pid_t: String] = [:]
            for application in NSWorkspace.shared.runningApplications {
                if let bundleID = application.bundleIdentifier, bundleIDs.contains(bundleID) { processes[application.processIdentifier] = bundleID }
            }
            return processes
        },
        windows: { processID in
            let listed = (CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]]) ?? []
            return listed.compactMap { window in
                guard window[kCGWindowOwnerPID] as? pid_t == processID, let id = window[kCGWindowNumber] as? CGWindowID,
                      let frame = (window[kCGWindowBounds] as? NSDictionary).flatMap({ CGRect(dictionaryRepresentation: $0) }) else { return nil }
                return PrivateWindows.ServerWindow(id: id, frame: frame)
            }
        },
        scriptedWindows: BrowserScripting.windows(of:),
        control: BrowserScripting.control(of:),
        existingWindows: { ids in
            let numbers = ids.map { UnsafeRawPointer(bitPattern: UInt($0)) }
            let list = numbers.withUnsafeBufferPointer { CFArrayCreate(nil, UnsafeMutablePointer(mutating: $0.baseAddress), $0.count, nil) }
            let found = (list.flatMap { CGWindowListCreateDescriptionFromArray($0) } as? [[CFString: Any]]) ?? []
            return Set(found.compactMap { $0[kCGWindowNumber] as? CGWindowID })
        }
    )
}
