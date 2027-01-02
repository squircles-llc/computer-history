import Foundation
import Synchronization
import Testing
@testable import App

@Suite struct AppCounterpartsTests {
    private func defaults() throws -> UserDefaults {
        try #require(UserDefaults(suiteName: "AppCounterpartsTests-\(UUID().uuidString)"))
    }

    /// An app whose bundle does not answer in time keeps the counterparts it last declared,
    /// in a later launch too, and a late answer that changes them is announced.
    @Test(.timeLimit(.minutes(1))) func anAppThatDoesNotAnswerKeepsItsKnownCounterparts() async throws {
        let store = try defaults()
        #expect(AppCounterparts(defaults: store, read: { _ in ["com.example.phone"] }).counterparts(of: "com.example.App") == ["com.example.phone"])

        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let later = AppCounterparts(defaults: store, read: { _ in
            release.wait()
            return ["com.example.pad"]
        }, patience: .milliseconds(200))
        let announced = NotificationCenter.default.notifications(named: AppCounterparts.didChangeNotification, object: later)
        let start = ContinuousClock.now
        #expect(later.counterparts(of: "com.example.app") == ["com.example.phone"])
        // Asked once: the second caller does not wait again.
        #expect(later.counterparts(of: "com.example.app") == ["com.example.phone"])
        #expect(ContinuousClock.now - start < .seconds(1))
        #expect(later.revision == 0)

        release.signal()
        let iterator = announced.makeAsyncIterator()
        _ = await iterator.next()
        #expect(later.revision == 1)
        #expect(later.counterparts(of: "com.example.app") == ["com.example.pad"])
        let stuck = DispatchSemaphore(value: 0)
        defer { stuck.signal() }
        #expect(AppCounterparts(defaults: store, read: { _ in stuck.wait(); stuck.signal(); return [] }, patience: .milliseconds(100)).counterparts(of: "com.example.app") == ["com.example.pad"])
    }

    /// The recorders ask about the same apps as capture starts: they share one read and its answer.
    @Test(.timeLimit(.minutes(1))) func callersAtOnceShareOneRead() throws {
        let asked = Mutex(0)
        let counterparts = AppCounterparts(defaults: try defaults(), read: { _ in
            asked.withLock { $0 += 1 }
            Thread.sleep(forTimeInterval: 0.4)
            return ["com.example.phone"]
        }, patience: .seconds(5))
        let answers = Mutex<[[String]?]>([])
        DispatchQueue.concurrentPerform(iterations: 3) { _ in
            let answer = counterparts.counterparts(of: "com.example.app")
            answers.withLock { $0.append(answer) }
        }
        #expect(answers.withLock { $0 } == Array(repeating: ["com.example.phone"], count: 3))
        #expect(asked.withLock { $0 } == 1)
    }

    /// An app whose bundle is not to be had, as on a volume that is away, keeps the
    /// counterparts it last declared; the first answer in time is announced to no one.
    @Test func anAppThatIsAwayKeepsItsKnownCounterparts() throws {
        let store = try defaults()
        let first = AppCounterparts(defaults: store, read: { _ in ["com.example.phone"] })
        #expect(first.counterparts(of: "com.example.app") == ["com.example.phone"])
        #expect(first.revision == 0)
        let away = AppCounterparts(defaults: store, read: { _ in nil })
        #expect(away.counterparts(of: "com.example.app") == ["com.example.phone"])
        #expect(away.counterparts(of: "com.example.other") == [])
    }

    /// The counterparts of an app that has never answered are unknown, not none, until it does.
    /// Its first answer is announced once, also when it is that there are none or that the
    /// bundle is not to be had, and is known from then on.
    @Test(.timeLimit(.minutes(1)), arguments: [["x"], [], nil] as [[String]?])
    func anAppNeverAnsweredIsUnknownUntilItAnswers(_ answer: [String]?) async throws {
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let counterparts = AppCounterparts(defaults: try defaults(), read: { _ in release.wait(); return answer }, patience: .milliseconds(100))
        #expect(counterparts.counterparts(of: "com.example.app") == nil)
        #expect(counterparts.counterparts(of: "com.example.app") == nil)
        #expect(!ExcludedApps(["com.example.app"], counterparts: counterparts.counterparts(of:)).isResolved)
        #expect(counterparts.revision == 0)
        let announced = NotificationCenter.default.notifications(named: AppCounterparts.didChangeNotification, object: counterparts)
        release.signal()
        _ = await announced.makeAsyncIterator().next()
        #expect(counterparts.revision == 1)
        // The next question does not answer in time either.
        #expect(counterparts.counterparts(of: "com.example.app") == answer ?? [])
        #expect(counterparts.revision == 1)
    }
}
