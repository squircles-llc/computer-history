import Foundation
import Testing
@testable import App

@MainActor struct ClipboardObserverTests {
    /// The pasteboard as a test sets it, and what the observer did with it.
    final class Pasteboard {
        var count = 0
        var looks = 0
        var reads = 0
        var isOwnAppInFront = false
        var front: String?
        var apps: [Set<String>] = []
    }

    @Test func aCopyDuringAnExclusionIsNotReadAfterItEnds() {
        let pasteboard = Pasteboard()
        let observer = ClipboardObserver(changeCount: { pasteboard.count }, read: { _ in
            pasteboard.reads += 1
            return .clipboard(types: [], text: "Copy", files: [])
        })
        observer.start()
        observer.start(excluding: ExcludedApps(["editor"], counterparts: { _ in [] }))
        pasteboard.count += 1
        observer.start()
        #expect(observer.poll() == nil)
        #expect(pasteboard.reads == 0)
        pasteboard.count += 1
        observer.start()
        #expect(observer.poll() != nil)
        #expect(pasteboard.reads == 1)
    }

    /// What is copied while this app is in front is the app's own: it is not read, and
    /// not later either, when another app is in front.
    @Test func aCopyInTheAppItselfIsNotRead() {
        let pasteboard = Pasteboard()
        pasteboard.isOwnAppInFront = true
        let observer = ClipboardObserver(
            changeCount: { pasteboard.count },
            read: { _ in
                pasteboard.reads += 1
                return .clipboard(types: [], text: "Copy", files: [])
            },
            isOwnAppInFront: { pasteboard.isOwnAppInFront }
        )
        observer.start()
        pasteboard.count += 1
        #expect(observer.poll() == nil)
        pasteboard.isOwnAppInFront = false
        #expect(observer.poll() == nil)
        #expect(pasteboard.reads == 0)
        pasteboard.count += 1
        #expect(observer.poll() != nil)
    }

    /// A copy made in an excluded app just before another app came to the front is not read,
    /// and one made while several apps were in front names them all.
    @Test func aCopyIsOfTheAppsThatWereInFrontSinceTheLastLook() {
        let pasteboard = Pasteboard()
        pasteboard.front = "com.example.Vault"
        let observer = ClipboardObserver(
            changeCount: { pasteboard.count },
            read: { apps in
                pasteboard.apps.append(apps)
                return .clipboard(types: [], text: "Copy", files: [], apps: apps)
            },
            frontApp: { pasteboard.front }
        )
        observer.start(excluding: ExcludedApps(["com.example.vault"], counterparts: { _ in [] }))
        pasteboard.count += 1
        pasteboard.front = "editor"
        observer.frontAppChanged()
        #expect(observer.poll() == nil)
        #expect(pasteboard.apps.isEmpty)
        // The excluded app is no longer among the apps of the next look.
        pasteboard.count += 1
        #expect(observer.poll() != nil)
        pasteboard.front = "browser"
        observer.frontAppChanged()
        pasteboard.count += 1
        pasteboard.front = "editor"
        #expect(observer.poll() != nil)
        #expect(pasteboard.apps == [["editor"], ["editor", "browser"]])
    }

    @Test func aCopyWhileOffIsNotReadEvenWhenTheNextPollIsAfterRestart() {
        let pasteboard = Pasteboard()
        let observer = ClipboardObserver(
            changeCount: { pasteboard.looks += 1; return pasteboard.count },
            read: { _ in
                pasteboard.reads += 1
                return .clipboard(types: [], text: "Copy", files: [])
            }
        )
        #expect(observer.poll() == nil)
        #expect(pasteboard.looks == 0)
        observer.start()
        observer.stop()
        pasteboard.count += 1
        #expect(observer.poll() == nil)
        #expect(pasteboard.looks == 1)
        pasteboard.count += 1
        observer.start()
        #expect(observer.poll() == nil)
        #expect(pasteboard.reads == 0)

        observer.stop()
        observer.start()
        pasteboard.count += 1
        #expect(observer.poll() != nil)
        #expect(pasteboard.reads == 1)
    }
}
