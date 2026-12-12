import AppKit
import Synchronization
import Testing
@testable import App

/// Which windows are private, as every part of the app that records a window asks.
/// A browser window's frame, one for each `x`.
private func frame(_ x: CGFloat) -> CGRect { CGRect(x: x, y: 40, width: 800, height: 600) }

@Suite struct PrivateWindowsTests {
    private static let chrome = "com.google.Chrome"
    private static let safari = "com.apple.Safari"
    private static let chromeProcess: pid_t = 7

    /// A Mac with Chrome, which declares the mode of its windows, and Safari, which does not;
    /// the test sets Chrome's windows and what it answers.
    private final class FakeMac: Sendable {
        /// The window server's windows of Chrome's process.
        let windows = Mutex<[PrivateWindows.ServerWindow]>([])
        /// What Chrome answers.
        let answer = Mutex<Result<BrowserScripting.Windows, BrowserScripting.Failure>>(.success(.init(normal: [], all: [])))
        let asks = Mutex(0)
        /// Whether the user lets the app control Chrome, as the system says without asking.
        let control = Mutex(PermissionState.allowed)
        let running = Mutex<Set<String>>([PrivateWindowsTests.chrome, PrivateWindowsTests.safari])

        var sources: PrivateWindows.Sources {
            PrivateWindows.Sources(
                browser: { $0 == PrivateWindowsTests.chrome ? PrivateBrowser(name: "Google Chrome", bundleID: $0) : nil },
                webBrowsers: { [PrivateWindowsTests.chrome, PrivateWindowsTests.safari] },
                processes: { bundleIDs in
                    bundleIDs.contains(PrivateWindowsTests.chrome) && self.running.withLock({ $0.contains(PrivateWindowsTests.chrome) })
                        ? [PrivateWindowsTests.chromeProcess: PrivateWindowsTests.chrome] : [:]
                },
                windows: { $0 == PrivateWindowsTests.chromeProcess ? self.windows.withLock { $0 } : [] },
                scriptedWindows: { _ in
                    self.asks.withLock { $0 += 1 }
                    return self.answer.withLock { $0 }
                },
                control: { _ in self.control.withLock { $0 } },
                existingWindows: { ids in Set(self.windows.withLock { $0 }.map(\.id)).intersection(ids) }
            )
        }

        /// Chrome with a normal and a private window, and a window of its own that is neither.
        func normalAndPrivate() {
            windows.withLock {
                $0 = [.init(id: 1, frame: frame(0)), .init(id: 2, frame: frame(100)), .init(id: 3, frame: CGRect(x: 0, y: 0, width: 1, height: 1))]
            }
            answer.withLock { $0 = .success(.init(normal: [frame(0)], all: [frame(100), frame(0)])) }
        }
    }

    private func window(_ id: CGWindowID, _ bundleID: String = Self.chrome) -> PrivateWindows.Window {
        PrivateWindows.Window(id: id, processID: bundleID == Self.chrome ? Self.chromeProcess : 9, bundleID: bundleID)
    }

    @Test func aWindowIsPrivateByTheModeItsBrowserGives() {
        let mac = FakeMac()
        mac.normalAndPrivate()
        let windows = PrivateWindows(sources: mac.sources)
        let judged: [CGWindowID: Bool?] = [1: false, 2: true, 3: true]
        #expect(windows.privacy(of: [window(1), window(2), window(3), window(4, Self.safari)]) == judged)
        #expect(windows.leftOut(of: [window(1), window(2), window(3), window(4, Self.safari)]) == [2, 3])
        #expect(!windows.leavesOut(processID: Self.chromeProcess, bundleID: Self.chrome, windowID: 1))
        #expect(windows.leavesOut(processID: Self.chromeProcess, bundleID: Self.chrome, windowID: 2))
        // A browser that does not declare the mode is not covered.
        #expect(!windows.leavesOut(processID: 9, bundleID: Self.safari, windowID: 4))
        #expect(windows.coveredBrowsers.map(\.browser.name) == ["Google Chrome"])
        #expect(windows.coveredBrowsers.map(\.control) == [.allowed])
    }

    /// A window's mode cannot change: a judged window keeps its judgment, and the browser is
    /// asked again only for a window it has not judged.
    @Test func theBrowserIsAskedOnlyForWindowsNotJudged() {
        let mac = FakeMac()
        mac.normalAndPrivate()
        let windows = PrivateWindows(sources: mac.sources, lookInterval: .seconds(3600))
        _ = windows.leftOut(of: [window(1), window(2), window(3)])
        _ = windows.leftOut(of: [window(1), window(2), window(3)])
        #expect(mac.asks.withLock { $0 } == 1)
        // A new normal window.
        mac.windows.withLock { $0.append(.init(id: 5, frame: frame(200))) }
        mac.answer.withLock { $0 = .success(.init(normal: [frame(0), frame(200)], all: [frame(100), frame(0), frame(200)])) }
        #expect(windows.leftOut(of: [window(1), window(5)]).isEmpty)
        #expect(mac.asks.withLock { $0 } == 2)
    }

    /// Without its private window, a browser's own windows that are none of its windows (a
    /// menu, a bar) are no longer left out.
    @Test func aBrowsersOtherWindowsAreLeftOutWhileItHasAPrivateWindow() {
        let mac = FakeMac()
        mac.windows.withLock { $0 = [.init(id: 1, frame: frame(0)), .init(id: 3, frame: CGRect(x: 0, y: 0, width: 1, height: 1))] }
        mac.answer.withLock { $0 = .success(.init(normal: [frame(0)], all: [frame(0)])) }
        let windows = PrivateWindows(sources: mac.sources, lookInterval: .zero)
        #expect(windows.leftOut(of: [window(1), window(3)]).isEmpty)
        mac.normalAndPrivate()
        #expect(windows.leftOut(of: [window(1), window(2), window(3)]) == [2, 3])
        #expect(windows.hasPrivateWindow(bundleID: Self.chrome) == true)
        // The private window closes.
        mac.windows.withLock { $0.removeAll { $0.id == 2 } }
        mac.answer.withLock { $0 = .success(.init(normal: [frame(0)], all: [frame(0)])) }
        #expect(windows.hasPrivateWindow(bundleID: Self.chrome) == false)
        #expect(windows.leftOut(of: [window(1), window(3)]).isEmpty)
    }

    /// Windows at one frame of which some are normal and some are not, as many windows as the
    /// browser gives at a frame, and windows that moved while the browser answered, cannot be
    /// judged: they are left out, and judged again later.
    @Test func aWindowThatCannotBeMatchedIsLeftOut() {
        let normal = PrivateWindows.ServerWindow(id: 1, frame: frame(0))
        let hidden = PrivateWindows.ServerWindow(id: 2, frame: frame(0))
        let judged = PrivateWindows.judge([normal, hidden], before: [normal, hidden], scripted: .init(normal: [frame(0)], all: [frame(0), frame(0)]))
        #expect(judged.verdicts.isEmpty)
        #expect(judged.unmatched == [1, 2])
        // The window server lists two windows at a frame where the browser has one.
        let counted = PrivateWindows.judge([normal, hidden], before: [normal, hidden], scripted: .init(normal: [frame(0)], all: [frame(0)]))
        #expect(counted.unmatched == [1, 2])
        // Two normal windows at one frame are both normal.
        let both = PrivateWindows.judge([normal, hidden], before: [normal, hidden], scripted: .init(normal: [frame(0), frame(0)], all: [frame(0), frame(0)]))
        #expect(both.verdicts == [1: PrivateWindows.Judgment.normal, 2: .normal])
        // A window that moved, or opened, while the browser answered.
        let moved = PrivateWindows.ServerWindow(id: 1, frame: frame(100))
        let late = PrivateWindows.ServerWindow(id: 3, frame: frame(200))
        let changed = PrivateWindows.judge([moved, late], before: [normal], scripted: .init(normal: [frame(100), frame(200)], all: [frame(100), frame(200)]))
        #expect(changed.verdicts.isEmpty)
        #expect(changed.unmatched == [1, 3])
        // A window that closed while the browser answered is not judged by the answer, nor
        // the window that shared its frame.
        let closed = PrivateWindows.judge([normal], before: [normal, hidden], scripted: .init(normal: [frame(0)], all: [frame(0)]))
        #expect(closed.unmatched == [1, 2])
        let apart = PrivateWindows.ServerWindow(id: 4, frame: frame(300))
        let closedApart = PrivateWindows.judge([normal], before: [normal, apart], scripted: .init(normal: [frame(0)], all: [frame(0)]))
        #expect(closedApart.unmatched == [4])
        #expect(closedApart.verdicts == [1: PrivateWindows.Judgment.normal])
        // Frames the window server gives in fractions of a point.
        let fraction = PrivateWindows.ServerWindow(id: 1, frame: frame(0).offsetBy(dx: 0.25, dy: 0))
        #expect(PrivateWindows.judge([fraction], before: [fraction], scripted: .init(normal: [], all: [frame(0)])).verdicts == [1: PrivateWindows.Judgment.private])

        let mac = FakeMac()
        mac.windows.withLock { $0 = [normal, hidden] }
        mac.answer.withLock { $0 = .success(.init(normal: [frame(0)], all: [frame(0), frame(0)])) }
        let windows = PrivateWindows(sources: mac.sources, lookInterval: .zero)
        #expect(windows.leftOut(of: [window(1), window(2)]) == [1, 2])
        mac.windows.withLock { $0 = [normal, PrivateWindows.ServerWindow(id: 2, frame: frame(100))] }
        mac.answer.withLock { $0 = .success(.init(normal: [frame(0)], all: [frame(0), frame(100)])) }
        #expect(windows.leftOut(of: [window(1), window(2)]) == [2])
    }

    /// A browser that does not answer may have a private window: its windows are left out,
    /// and it is not asked again until a moment has passed.
    @Test func aBrowserThatDoesNotAnswerIsLeftOut() {
        let mac = FakeMac()
        mac.normalAndPrivate()
        mac.answer.withLock { $0 = .failure(.noAnswer) }
        let windows = PrivateWindows(sources: mac.sources, lookInterval: .seconds(3600))
        #expect(windows.leftOut(of: [window(1), window(2)]) == [1, 2])
        #expect(windows.leavesOut(processID: Self.chromeProcess, bundleID: Self.chrome, windowID: 1))
        #expect(windows.hasPrivateWindow(bundleID: Self.chrome) == nil)
        #expect(windows.browsersLeftOut() == [Self.chrome])
        #expect(mac.asks.withLock { $0 } == 1)
    }

    /// A browser the user does not let the app control is not covered: its windows are
    /// recorded, and its sound. The system's request is asked for once a process, while the
    /// user has not decided; once the answer may have changed, the browser is asked again.
    @Test func aBrowserTheAppMayNotControlIsNotCovered() {
        let mac = FakeMac()
        mac.normalAndPrivate()
        mac.answer.withLock { $0 = .failure(.notAllowed(.notDecided)) }
        let windows = PrivateWindows(sources: mac.sources, lookInterval: .zero)
        let requests = Mutex<[pid_t]>([])
        let changes = Mutex(0)
        windows.onControlNotDecided { processID in requests.withLock { $0.append(processID) } }
        windows.onControlChange { changes.withLock { $0 += 1 } }
        #expect(windows.leftOut(of: [window(1), window(2)]).isEmpty)
        #expect(windows.hasPrivateWindow(bundleID: Self.chrome) == false)
        #expect(windows.browsersLeftOut().isEmpty)
        #expect(windows.coveredBrowsers.map(\.control) == [.notDecided])
        // Until the answer may have changed, the browser is not asked again.
        #expect(mac.asks.withLock { $0 } == 1)
        windows.controlMayHaveChanged()
        #expect(windows.leftOut(of: [window(1), window(2)]).isEmpty)
        #expect(mac.asks.withLock { $0 } == 2)
        #expect(requests.withLock { $0 } == [Self.chromeProcess])
        // The user allows it.
        mac.answer.withLock { $0 = .success(.init(normal: [frame(0)], all: [frame(100), frame(0)])) }
        windows.controlMayHaveChanged()
        #expect(windows.leftOut(of: [window(1), window(2)]) == [2])
        #expect(windows.coveredBrowsers.map(\.control) == [.allowed])
        #expect(changes.withLock { $0 } == 2)
    }

    /// What the user changes in System Settings is read at each check of the permissions,
    /// without asking: a browser no longer allowed is no longer covered, and one allowed again
    /// is asked at once.
    @Test func aChangeInSystemSettingsIsReadAtTheNextCheck() {
        let mac = FakeMac()
        mac.normalAndPrivate()
        let windows = PrivateWindows(sources: mac.sources, lookInterval: .seconds(3600))
        let changes = Mutex(0)
        windows.onControlChange { changes.withLock { $0 += 1 } }
        #expect(windows.leftOut(of: [window(1), window(2)]) == [2])
        mac.control.withLock { $0 = .refused }
        windows.controlMayHaveChangedInSettings()
        #expect(windows.coveredBrowsers.map(\.control) == [.refused])
        #expect(windows.leftOut(of: [window(1), window(2)]).isEmpty)
        #expect(windows.browsersLeftOut().isEmpty)
        // A state not decided, read at a check, leaves the one request to the next question.
        mac.control.withLock { $0 = .notDecided }
        windows.controlMayHaveChangedInSettings()
        #expect(windows.coveredBrowsers.map(\.control) == [.refused])
        mac.control.withLock { $0 = .allowed }
        windows.controlMayHaveChangedInSettings()
        #expect(windows.leftOut(of: [window(1), window(2)]) == [2])
        #expect(windows.browsersLeftOut() == [Self.chrome])
        #expect(changes.withLock { $0 } == 3)
    }

    /// An element in no window (the menu bar) of a covered browser is left out while the
    /// browser has a private window open.
    @Test func anElementInNoWindowFollowsItsBrowser() {
        let mac = FakeMac()
        mac.windows.withLock { $0 = [.init(id: 1, frame: frame(0))] }
        mac.answer.withLock { $0 = .success(.init(normal: [frame(0)], all: [frame(0)])) }
        let windows = PrivateWindows(sources: mac.sources, lookInterval: .zero)
        #expect(!windows.leavesOut(processID: Self.chromeProcess, bundleID: Self.chrome, windowID: nil))
        mac.normalAndPrivate()
        #expect(windows.leavesOut(processID: Self.chromeProcess, bundleID: Self.chrome, windowID: nil))
    }

    /// Whether a browser has a private window is asked again only when its windows changed,
    /// and at most once an interval.
    @Test func aBrowserIsAskedAgainWhenItsWindowsChange() {
        let mac = FakeMac()
        mac.windows.withLock { $0 = [.init(id: 1, frame: frame(0))] }
        mac.answer.withLock { $0 = .success(.init(normal: [frame(0)], all: [frame(0)])) }
        let windows = PrivateWindows(sources: mac.sources, lookInterval: .zero)
        #expect(windows.hasPrivateWindow(bundleID: Self.chrome) == false)
        #expect(windows.hasPrivateWindow(bundleID: Self.chrome) == false)
        #expect(mac.asks.withLock { $0 } == 1)
        mac.normalAndPrivate()
        #expect(windows.hasPrivateWindow(bundleID: Self.chrome) == true)
        #expect(windows.browsersLeftOut() == [Self.chrome])
        #expect(mac.asks.withLock { $0 } == 2)
        // A browser that does not run has no private window.
        mac.running.withLock { $0 = [] }
        #expect(windows.hasPrivateWindow(bundleID: Self.chrome) == false)
        #expect(windows.browsersLeftOut().isEmpty)

        // Windows that changed within the interval make it unknown until the browser is
        // asked again.
        let slow = FakeMac()
        let held = PrivateWindows(sources: slow.sources, lookInterval: .seconds(3600))
        #expect(held.hasPrivateWindow(bundleID: Self.chrome) == false)
        slow.normalAndPrivate()
        #expect(held.hasPrivateWindow(bundleID: Self.chrome) == nil)
        #expect(held.browsersLeftOut() == [Self.chrome])
        #expect(slow.asks.withLock { $0 } == 1)
    }

    /// A browser that answered once and then does not answer is unknown again: its last
    /// answer does not hold.
    @Test func aBrowserThatStopsAnsweringIsUnknown() {
        let mac = FakeMac()
        mac.windows.withLock { $0 = [.init(id: 1, frame: frame(0)), .init(id: 3, frame: CGRect(x: 0, y: 0, width: 1, height: 1))] }
        mac.answer.withLock { $0 = .success(.init(normal: [frame(0)], all: [frame(0)])) }
        let windows = PrivateWindows(sources: mac.sources, lookInterval: .zero)
        #expect(windows.hasPrivateWindow(bundleID: Self.chrome) == false)
        #expect(windows.leftOut(of: [window(1), window(3)]).isEmpty)
        mac.windows.withLock { $0.append(.init(id: 2, frame: frame(100))) }
        mac.answer.withLock { $0 = .failure(.noAnswer) }
        #expect(windows.hasPrivateWindow(bundleID: Self.chrome) == nil)
        // The window judged normal stays normal; the others cannot be judged.
        #expect(windows.leftOut(of: [window(1), window(2), window(3)]) == [2, 3])
    }

    /// What a process said is forgotten when it ends, so that another process given its
    /// number is asked afresh.
    @Test func whatAProcessSaidIsForgottenWhenItEnds() {
        let mac = FakeMac()
        mac.normalAndPrivate()
        mac.answer.withLock { $0 = .failure(.notAllowed(.refused)) }
        let windows = PrivateWindows(sources: mac.sources, lookInterval: .zero)
        #expect(windows.leftOut(of: [window(1), window(2)]).isEmpty)
        mac.normalAndPrivate()
        #expect(windows.leftOut(of: [window(1), window(2)]).isEmpty)
        windows.processDidEnd(Self.chromeProcess)
        #expect(windows.leftOut(of: [window(1), window(2)]) == [2])
    }

    /// While the setting is off, no window is private and no browser is asked, at once; turned
    /// on again, the same windows are private again at once.
    @Test func theSettingTakesEffectAtOnceBothWays() {
        let mac = FakeMac()
        mac.normalAndPrivate()
        let windows = PrivateWindows(sources: mac.sources, lookInterval: .zero)
        #expect(windows.leftOut(of: [window(1), window(2)]) == [2])
        windows.isOn = false
        let asks = mac.asks.withLock { $0 }
        #expect(windows.leftOut(of: [window(1), window(2)]).isEmpty)
        #expect(!windows.leavesOut(processID: Self.chromeProcess, bundleID: Self.chrome, windowID: 2))
        #expect(windows.hasPrivateWindow(bundleID: Self.chrome) == false)
        #expect(windows.browsersLeftOut().isEmpty)
        #expect(mac.asks.withLock { $0 } == asks)
        windows.isOn = true
        #expect(windows.leftOut(of: [window(1), window(2)]) == [2])
        #expect(windows.browsersLeftOut() == [Self.chrome])
    }

    /// The windows of an answer: a record for each, with its mode and its frame, a QuickDraw
    /// rectangle (top, left, bottom and right), as Chrome gives them.
    @Test func windowsAreReadFromTheBrowsersAnswer() throws {
        func code(_ text: String) -> AEKeyword { text.utf8.reduce(0) { $0 << 8 | AEKeyword($1) } }
        func window(_ mode: String?, _ sides: [Int16]) -> NSAppleEventDescriptor {
            var sides = sides
            let record = NSAppleEventDescriptor.record()
            if let mode { record.setDescriptor(NSAppleEventDescriptor(string: mode), forKeyword: code("mode")) }
            record.setDescriptor(NSAppleEventDescriptor(descriptorType: DescType(typeQDRectangle), bytes: &sides, length: 8)!, forKeyword: code("pbnd"))
            record.setDescriptor(NSAppleEventDescriptor(string: "Some page"), forKeyword: code("pnam"))
            return record
        }
        let answer = NSAppleEventDescriptor.list()
        answer.insert(window("incognito", [74, 44, 1440, 1244]), at: 1)
        answer.insert(window("normal", [52, 22, 1418, 1222]), at: 2)
        answer.insert(window("normal", [-30, -1500, 870, -100]), at: 3)
        let windows = try BrowserScripting.windows(answer)
        #expect(windows.normal == [CGRect(x: 22, y: 52, width: 1200, height: 1366), CGRect(x: -1500, y: -30, width: 1400, height: 900)])
        #expect(windows.all.count == 3)
        #expect(windows.hasPrivateWindow)
        #expect(try BrowserScripting.windows(.list()) == BrowserScripting.Windows(normal: [], all: []))
        let withoutMode = NSAppleEventDescriptor.list()
        withoutMode.insert(window(nil, [0, 0, 10, 10]), at: 1)
        #expect(throws: BrowserScripting.Failure.noAnswer) { _ = try BrowserScripting.windows(withoutMode) }
        #expect(throws: BrowserScripting.Failure.noAnswer) { _ = try BrowserScripting.windows(NSAppleEventDescriptor(string: "normal")) }
    }

    /// A browser is covered when its scripting dictionary gives its windows a mode.
    @Test func aBrowserIsCoveredByItsScriptingDictionary() throws {
        let chrome = """
        <dictionary><suite name="Chromium Suite" code="CrSu">
        <class name="window" code="cwin"><property name="mode" code="mode" type="text" access="r"/></class>
        </suite></dictionary>
        """
        let other = """
        <dictionary><suite name="Standard Suite" code="????">
        <class name="window" code="cwin"><property name="name" code="pnam" type="text"/></class>
        <class name="document" code="docu"><property name="mode" code="mode" type="text"/></class>
        </suite></dictionary>
        """
        let extended = """
        <dictionary><suite name="Browser Suite" code="BrSu">
        <class-extension extends="window"><property name="mode" code="mode" type="text"/></class-extension>
        </suite></dictionary>
        """
        #expect(PrivateBrowser.declaresWindowMode(try XMLDocument(xmlString: chrome)))
        #expect(!PrivateBrowser.declaresWindowMode(try XMLDocument(xmlString: other)))
        #expect(PrivateBrowser.declaresWindowMode(try XMLDocument(xmlString: extended)))
    }

    /// The browsers installed on this Mac that are covered, and what judging the windows on
    /// screen costs each frame once each was asked.
    @Test(.liveSystem) func judgingTheWindowsOnScreenIsCheap() throws {
        let windows = PrivateWindows(sources: .real)
        windows.prepare()
        print("Covered: \(windows.coveredBrowsers.map(\.browser.name))")
        let listed = (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]]) ?? []
        let shown = listed.compactMap { window -> PrivateWindows.Window? in
            guard let processID = window[kCGWindowOwnerPID] as? pid_t, let number = window[kCGWindowNumber] as? CGWindowID else { return nil }
            return PrivateWindows.Window(id: number, processID: processID, bundleID: NSRunningApplication(processIdentifier: processID)?.bundleIdentifier ?? "")
        }
        let first = ContinuousClock.now
        _ = windows.leftOut(of: shown)
        let firstDuration = ContinuousClock.now - first
        let rounds = 1000
        let start = ContinuousClock.now
        for _ in 0..<rounds { _ = windows.leftOut(of: shown) }
        let each = (ContinuousClock.now - start) / rounds
        print("\(shown.count) windows, \(shown.filter { windows.browser($0.bundleID) != nil }.count) of covered browsers: first \(firstDuration), then \(each) a frame")
        #expect(each < .milliseconds(1))
    }
}
