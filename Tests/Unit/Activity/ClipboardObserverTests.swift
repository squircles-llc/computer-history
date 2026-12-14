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
    }

    @Test func aCopyDuringAnExclusionIsNotReadAfterItEnds() {
        let pasteboard = Pasteboard()
        let observer = ClipboardObserver(changeCount: { pasteboard.count }, read: {
            pasteboard.reads += 1
            return .clipboard(types: [], text: "Copy", files: [])
        })
        observer.start()
        observer.start(excluding: ["editor"])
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
            read: {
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

    @Test func aCopyWhileOffIsNotReadEvenWhenTheNextPollIsAfterRestart() {
        let pasteboard = Pasteboard()
        let observer = ClipboardObserver(
            changeCount: { pasteboard.looks += 1; return pasteboard.count },
            read: {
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
