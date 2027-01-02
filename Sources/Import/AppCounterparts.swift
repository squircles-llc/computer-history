import AppKit
import Synchronization
import os

/// The identifiers that installed apps declare for themselves on other platforms
/// (`LSCounterpartIdentifiers`), which exclusions take in with the app.
///
/// They are read from the app's bundle, which can wait without end on a volume that does not
/// answer, and they are asked for as capture starts. So the read is bounded (`SystemCallThreads`),
/// and the last answer about each app is kept where it outlasts the process: an app that does not
/// answer in time is taken with what it last declared, and an exclusion never loses an app's
/// counterparts because its bundle was slow. An app that has not answered yet and never did is not
/// one without counterparts: they are unknown until it answers. An answer that changes what is
/// known bumps `revision` and posts `didChangeNotification` on the main thread, so the recorders
/// take the exclusions in again while they run, and what waited for the answer goes on.
nonisolated final class AppCounterparts: Sendable {
    static let shared = AppCounterparts(defaults: .standard, read: { bundleID in
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID), let bundle = Bundle(url: url) else { return nil }
        return bundle.object(forInfoDictionaryKey: "LSCounterpartIdentifiers") as? [String] ?? []
    })

    nonisolated static let didChangeNotification = Notification.Name("AppCounterpartsDidChange")

    private static let defaultsKey = "AppCounterparts"

    private nonisolated(unsafe) let defaults: UserDefaults
    private let read: @Sendable (String) -> [String]?
    private let calls: SystemCallThreads
    private struct State {
        /// The last answer about each app, by bundle identifier in lower case.
        var known: [String: [String]]
        /// The apps whose bundle was last not to be had, and never was before. It is not kept
        /// between launches: a volume that was away can be back.
        var unavailable: Set<String> = []
        /// The apps someone went on without an answer about, until one comes.
        var unanswered: Set<String> = []
        var revision = 0

        /// What an app is taken to declare when it does not answer.
        func last(_ key: String) -> [String]? { known[key] ?? (unavailable.contains(key) ? [] : nil) }
    }

    private let state: Mutex<State>

    /// - Parameters:
    ///   - defaults: Where the answers are kept between launches.
    ///   - read: Reads an app's counterparts from its bundle, `nil` when the bundle is not to be
    ///     had (the app is gone, or on a volume that is away); it can wait without end.
    init(defaults: UserDefaults, read: @escaping @Sendable (String) -> [String]?, patience: Duration = .milliseconds(500)) {
        self.defaults = defaults
        self.read = read
        calls = SystemCallThreads(label: "App counterparts", width: .max, patience: patience)
        state = Mutex(State(known: defaults.dictionary(forKey: Self.defaultsKey) as? [String: [String]] ?? [:]))
    }

    /// Bumped by every answer that is announced, together with what is known.
    var revision: Int { state.withLock { $0.revision } }

    /// The app's counterparts as its bundle declares them, or as it last declared them when
    /// it does not answer in time or its bundle is not to be had; `nil` while it has not
    /// answered and never did.
    func counterparts(of bundleID: String) -> [String]? {
        let key = bundleID.lowercased()
        let read = read
        if let answer = calls.runWaiting(key, group: key, late: { [weak self] in self?.learn($0, about: key) }, { read(bundleID) }) {
            return learn(answer, about: key)
        }
        // The answer can come between the end of the wait and this.
        let (last, isFirst) = state.withLock { state -> ([String]?, Bool) in
            if let last = state.last(key) { return (last, false) }
            return (nil, state.unanswered.insert(key).inserted)
        }
        if isFirst {
            Logger(subsystem: "Import", category: "AppCounterparts").error(
                "No answer about the counterparts of \(bundleID, privacy: .public), and none known: excluded without them until it answers"
            )
        }
        return last
    }

    /// Keeps an answer, `nil` when the bundle is not to be had, and announces it when someone may
    /// have gone on with another or with none.
    /// - Returns: What is known of the app now.
    @discardableResult
    private func learn(_ answer: [String]?, about key: String) -> [String] {
        let (counterparts, isNews) = state.withLock { state in
            let last = state.last(key)
            if let answer {
                state.unavailable.remove(key)
                if state.known[key] != answer {
                    state.known[key] = answer
                    defaults.set(state.known, forKey: Self.defaultsKey)
                }
            } else if last == nil {
                state.unavailable.insert(key)
            }
            let now = answer ?? last ?? []
            let wasUnanswered = state.unanswered.remove(key) != nil
            let isNews = wasUnanswered || (last != nil && last != now)
            if isNews { state.revision += 1 }
            return (now, isNews)
        }
        if isNews {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
            }
        }
        return counterparts
    }
}
