import Foundation
import Testing
@testable import App

@MainActor struct ClipboardObserverTests {
    /// The pasteboard as a test sets it, and what the observer did with it.
    final class Pasteboard {
        var count = 0
        var looks = 0
        var copies: [Date] = []
    }

    @Test func aCopyDuringAnExclusionIsNotReadAfterItEnds() {
        let pasteboard = Pasteboard()
        let observer = ClipboardObserver(changeCount: { pasteboard.count }, read: { since in
            pasteboard.copies.append(since)
            return .clipboard(types: [], text: "Copy", files: [], since: since)
        })
        let start = Date(timeIntervalSince1970: 100)
        observer.start(at: start)
        observer.start(at: start.addingTimeInterval(1), excluding: ["editor"])
        pasteboard.count += 1
        let included = start.addingTimeInterval(2)
        observer.start(at: included)
        #expect(observer.poll(at: included) == nil)
        #expect(pasteboard.copies.isEmpty)
        pasteboard.count += 1
        observer.start(at: included.addingTimeInterval(1))
        #expect(observer.poll(at: included.addingTimeInterval(2)) != nil)
        #expect(pasteboard.copies == [included])
    }

    @Test func aCopyWhileOffIsNotReadEvenWhenTheNextPollIsAfterRestart() {
        let pasteboard = Pasteboard()
        let observer = ClipboardObserver(
            changeCount: { pasteboard.looks += 1; return pasteboard.count },
            read: { since in
                pasteboard.copies.append(since)
                return .clipboard(types: [], text: "Copy", files: [], since: since)
            }
        )
        let start = Date(timeIntervalSince1970: 100)
        #expect(observer.poll(at: start) == nil)
        #expect(pasteboard.looks == 0)
        observer.start(at: start)
        observer.stop()
        pasteboard.count += 1
        #expect(observer.poll(at: start.addingTimeInterval(1)) == nil)
        #expect(pasteboard.looks == 1)
        pasteboard.count += 1
        observer.start(at: start.addingTimeInterval(2))
        #expect(observer.poll(at: start.addingTimeInterval(3)) == nil)
        #expect(pasteboard.copies.isEmpty)

        observer.stop()
        let resumed = start.addingTimeInterval(10)
        observer.start(at: resumed)
        pasteboard.count += 1
        #expect(observer.poll(at: resumed.addingTimeInterval(1)) != nil)
        #expect(pasteboard.copies == [resumed])
    }
}
