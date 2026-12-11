import AppKit
import Foundation
import Testing
@testable import App

/// How the app comes in front of the user, and that every window it opens comes through
/// `Foreground`.
@MainActor @Suite struct ForegroundTests {
    /// A foreground that records what it is asked, in order.
    @MainActor private final class Recorder {
        var calls: [String] = []
        var frontmost: NSRunningApplication?
        var acceptsFrontmost = true

        var foreground: Foreground {
            Foreground(
                requestActivation: { self.calls.append("request") },
                makeFrontmost: { self.calls.append("frontmost"); return self.acceptsFrontmost },
                frontmostApplication: { self.calls.append("read"); return self.frontmost }
            )
        }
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

    @Test func theAppThatWasInFrontIsGivenWhenItIsAnother() throws {
        let recorder = Recorder()
        #expect(recorder.foreground.bringForward() == nil)
        recorder.frontmost = .current
        #expect(recorder.foreground.bringForward() == nil)
        let other = try #require(NSWorkspace.shared.runningApplications.first { $0 != .current })
        recorder.frontmost = other
        #expect(recorder.foreground.bringForward() == other)
    }

    /// The calls that activate the app or put one of its windows or alerts in front for
    /// the user. Outside `Foreground` none is made: a window opened without it can come
    /// below the active app's windows.
    private static let callsThatBringForward = [
        "NSApp.activate(", ".activate(ignoringOtherApps", "kAXFrontmostAttribute",
        "makeKeyAndOrderFront(", "runModal()", "orderFrontStandardAboutPanel(",
    ]

    /// The app's sources, two folders above this file's folder.
    nonisolated static let sources = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Sources")

    @Test func everyWindowIsBroughtInThroughForeground() throws {
        let files = try #require(FileManager.default.enumerator(at: Self.sources, includingPropertiesForKeys: nil))
            .compactMap { $0 as? URL }
            .filter { $0.pathExtension == "swift" }
        #expect(files.count > 50)
        var found: [String] = []
        for file in files where file.lastPathComponent != "Foreground.swift" {
            let lines = try String(contentsOf: file, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false)
            for (number, line) in lines.enumerated() where !line.trimmingCharacters(in: .whitespaces).hasPrefix("//") {
                for call in Self.callsThatBringForward where line.contains(call) {
                    found.append("\(file.lastPathComponent):\(number + 1): \(call)")
                }
            }
        }
        #expect(found.isEmpty, "Windows brought in without Foreground: \(found)")
    }
}
