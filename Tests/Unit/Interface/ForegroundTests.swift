import AppKit
import Foundation
import Testing
@testable import App

/// How the app comes in front of the user, its place in the menu bar and the Dock while its
/// windows are open, and that every window it opens comes through `Foreground`.
@MainActor @Suite struct ForegroundTests {
    /// A Mac that records what it is asked, in order.
    @MainActor private final class Recorder {
        var calls: [String] = []
        var frontmost: NSRunningApplication?
        var acceptsFrontmost = true
        var isActive = true
        var keyWindow: NSWindow?
        /// The app's policy: the one it launched with until a change is accepted.
        var policy = NSApplication.ActivationPolicy.accessory
        var acceptsPolicy = true
        var modalResponse = NSApplication.ModalResponse.alertThirdButtonReturn
        /// The answer of the save panel, given when the test calls it.
        var answerSavePanel: ((NSApplication.ModalResponse) -> Void)?
        /// Its own notifications, so that no other window's reach it.
        let notificationCenter = NotificationCenter()

        lazy var foreground = Foreground(system: Foreground.System(
            requestActivation: { self.calls.append("request") },
            makeFrontmost: { self.calls.append("frontmost"); return self.acceptsFrontmost },
            frontmostApplication: { self.calls.append("read"); return self.frontmost },
            isActive: { self.isActive },
            keyWindow: { self.keyWindow },
            activationPolicy: { self.policy },
            setActivationPolicy: {
                self.calls.append($0 == .regular ? "regular" : "accessory")
                if self.acceptsPolicy { self.policy = $0 }
            },
            pointerDisplay: { nil }, displays: { [] },
            orderIn: { self.calls.append("order in \($0.title)") },
            orderInWithoutFocus: { self.calls.append("order in without focus \($0.title)") },
            runModal: { _ in self.calls.append("run"); return self.modalResponse },
            abortModal: { _ in self.calls.append("abort") },
            beginSavePanel: { _, completion in self.calls.append("begin"); self.answerSavePanel = completion },
            activate: { self.calls.append("give back to \($0.localizedName ?? "")") }
        ), notificationCenter: notificationCenter)

        func close(_ window: NSWindow) {
            notificationCenter.post(name: NSWindow.willCloseNotification, object: window)
        }
    }

    private static func window(_ title: String) -> NSWindow {
        let window = NSWindow(contentRect: .zero, styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.title = title
        return window
    }

    private static func otherApplication() throws -> NSRunningApplication {
        try #require(NSWorkspace.shared.runningApplications.first { $0 != .current && $0.localizedName != nil })
    }

    @Test func theAppAsksAndThenMakesItselfFrontmost() {
        let recorder = Recorder()
        recorder.foreground.bringForward()
        // The app in front is read before anything changes it; the public request comes
        // first, and the frontmost attribute, which the system does not decline, after it.
        #expect(recorder.calls == ["read", "request", "frontmost"])
    }

    @Test func theFrontmostAttributeIsSetAlsoWhenItIsRefused() {
        let recorder = Recorder()
        recorder.acceptsFrontmost = false
        recorder.foreground.bringForward()
        #expect(recorder.calls == ["read", "request", "frontmost"])
    }

    @Test func aWindowMakesTheAppRegularBeforeItIsActivatedAndAnAccessoryWhenItCloses() {
        let recorder = Recorder()
        let settings = Self.window("Settings")
        recorder.foreground.show(settings)
        // The menu bar follows the activation: the app is regular before it asks.
        #expect(recorder.calls == ["regular", "read", "request", "frontmost", "order in Settings"])
        #expect(recorder.foreground.hasOpenWindow)

        // Shown again, it is brought in front again and the policy stays.
        recorder.calls = []
        recorder.foreground.show(settings)
        #expect(recorder.calls == ["read", "request", "frontmost", "order in Settings"])

        // Another window's closing changes nothing; the last window's makes it an accessory.
        recorder.calls = []
        recorder.close(Self.window("Other"))
        #expect(recorder.calls.isEmpty)
        recorder.close(settings)
        #expect(recorder.calls == ["accessory"])
        #expect(!recorder.foreground.hasOpenWindow)
    }

    @Test func theAppStaysRegularWhileAnyWindowIsOpen() {
        let recorder = Recorder()
        let settings = Self.window("Settings")
        let other = Self.window("Other")
        recorder.foreground.show(settings)
        recorder.foreground.show(other)
        recorder.calls = []
        recorder.close(settings)
        #expect(recorder.calls.isEmpty)
        recorder.close(other)
        #expect(recorder.calls == ["accessory"])
    }

    @Test func theAppShownInTheDockStaysRegular() {
        let recorder = Recorder()
        recorder.foreground.showsInDock = true
        #expect(recorder.calls == ["regular"])
        let settings = Self.window("Settings")
        recorder.foreground.show(settings)
        recorder.close(settings)
        #expect(recorder.calls == ["regular", "read", "request", "frontmost", "order in Settings"])
        recorder.foreground.showsInDock = false
        #expect(recorder.calls.last == "accessory")
    }

    /// A Debug build made visible to tools has no `LSUIElement` and launches as a regular app:
    /// the Dock icon goes once the preferences are read, and Show in Dock keeps it.
    @Test func theAppThatLaunchedRegularBecomesAnAccessoryUnlessShownInTheDock() {
        let recorder = Recorder()
        recorder.policy = .regular
        recorder.foreground.showsInDock = false
        #expect(recorder.calls == ["accessory"])
        recorder.foreground.showsInDock = true
        recorder.foreground.showsInDock = true
        #expect(recorder.calls == ["accessory", "regular"])
    }

    /// A change the system refused is asked for again at the next change of what is wanted.
    @Test func aRefusedPolicyIsAskedForAgain() {
        let recorder = Recorder()
        recorder.acceptsPolicy = false
        recorder.foreground.showsInDock = true
        recorder.acceptsPolicy = true
        recorder.foreground.showsInDock = true
        #expect(recorder.calls == ["regular", "regular"])
    }

    @Test func theOverlayChangesNeitherTheMenuBarNorTheDockAndGivesTheKeyboardBack() throws {
        let recorder = Recorder()
        let other = try Self.otherApplication()
        recorder.frontmost = other
        let overlay = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        overlay.title = "Overlay"
        recorder.foreground.showOverlay(overlay)
        #expect(recorder.calls == ["read", "request", "frontmost", "order in Overlay"])
        recorder.calls = []
        recorder.foreground.overlayDidClose()
        #expect(recorder.calls == ["give back to \(other.localizedName!)"])
        // Given back once.
        recorder.calls = []
        recorder.foreground.overlayDidClose()
        #expect(recorder.calls.isEmpty)
    }

    @Test func theKeyboardIsNotGivenBackWhenTheUserHasMovedOn() throws {
        let recorder = Recorder()
        recorder.frontmost = try Self.otherApplication()
        let overlay = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        // To one of this app's windows.
        recorder.foreground.showOverlay(overlay)
        recorder.keyWindow = Self.window("Settings")
        recorder.calls = []
        recorder.foreground.overlayDidClose()
        #expect(recorder.calls.isEmpty)
        // To another app.
        recorder.keyWindow = nil
        recorder.isActive = false
        recorder.foreground.overlayDidClose()
        #expect(recorder.calls.isEmpty)
        // The app the user moves on to is not given back to later.
        recorder.isActive = true
        recorder.notificationCenter.post(name: NSApplication.didResignActiveNotification, object: NSApp)
        recorder.foreground.overlayDidClose()
        #expect(recorder.calls.isEmpty)
    }

    /// The quit confirmation, from the menu bar menu while another app is in front: the app
    /// comes in front before the alert runs, so the alert has the keyboard, and the app that
    /// was in front has it back when the app stays open.
    @Test func anAlertComesInFrontAndGivesTheKeyboardBack() throws {
        let recorder = Recorder()
        let other = try Self.otherApplication()
        recorder.frontmost = other
        let choice = QuitConfirmation.ask(through: recorder.foreground)
        #expect(choice == .cancel)
        #expect(recorder.calls == ["read", "request", "frontmost", "run", "give back to \(other.localizedName!)"])
    }

    @Test func anAlertChangesNeitherTheMenuBarNorTheDock() {
        let recorder = Recorder()
        recorder.modalResponse = .alertSecondButtonReturn
        #expect(QuitConfirmation.ask(through: recorder.foreground) == .quit)
        #expect(!recorder.calls.contains("regular") && !recorder.calls.contains("accessory"))
    }

    @Test func theSavePanelComesInFrontAndGivesTheKeyboardBackOnceAnswered() throws {
        let recorder = Recorder()
        let other = try Self.otherApplication()
        recorder.frontmost = other
        var answers: [NSApplication.ModalResponse] = []
        recorder.foreground.begin(NSSavePanel()) { answers.append($0) }
        #expect(recorder.calls == ["read", "request", "frontmost", "begin"])
        recorder.answerSavePanel?(.cancel)
        #expect(answers == [.cancel])
        #expect(recorder.calls.last == "give back to \(other.localizedName!)")
    }

    /// The calls that activate the app, change its place in the menu bar and the Dock, or put
    /// one of its windows, panels or alerts in front for the user. Outside `Foreground` none
    /// is made: a window opened without it can come below the active app's windows, keep
    /// another app's menu bar, or leave the keyboard with no window when it goes.
    private static let callsThatBringForward = [
        "NSApp.activate(", ".activate(ignoringOtherApps", "kAXFrontmostAttribute", "yieldActivation(",
        "setActivationPolicy(", "makeKeyAndOrderFront(", "orderFrontRegardless(", "runModal()", "orderFrontStandardAboutPanel(",
    ]

    /// A save panel's begin has a receiver, possibly on the preceding line.
    /// Comparing an enum case with the same name does not present a panel.
    private static func beginsPanel(_ line: Substring) -> Bool {
        line.contains(/(?:^\s*|[\w)\]?!])\.begin\s*(?:\{|\(\s*completionHandler\s*:)/)
    }

    @Test func aPanelCallIsDistinctFromAnEnumCase() {
        #expect(Self.beginsPanel("panel.begin { result in"))
        #expect(Self.beginsPanel("    .begin { result in"))
        #expect(Self.beginsPanel("panel?.begin(completionHandler: answer)"))
        #expect(!Self.beginsPanel("if decision == .begin {"))
    }

    /// The app's sources.
    nonisolated static let sources = RepositoryFolder.url.appending(path: "Sources")

    @Test func everyWindowIsBroughtInThroughForeground() throws {
        let files = try #require(FileManager.default.enumerator(at: Self.sources, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
        #expect(files.count > 50)
        var found: [String] = []
        // The stage gives `Foreground` the parts it works through on the stage's display.
        for file in files where !["Foreground.swift", "Stage.swift"].contains(file.lastPathComponent) {
            let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
            for (number, line) in lines.enumerated() where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                if Self.beginsPanel(line) { found.append("\(file.lastPathComponent):\(number + 1): .begin") }
                for call in Self.callsThatBringForward where line.contains(call) {
                    found.append("\(file.lastPathComponent):\(number + 1): \(call)")
                }
            }
        }
        #expect(found.isEmpty, "Windows brought in without Foreground: \(found)")
    }
}
