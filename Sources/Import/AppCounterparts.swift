import AppKit
import Synchronization
import os

/// The identifiers that installed apps declare for themselves on other platforms
/// (`LSCounterpartIdentifiers`), which exclusions take in with the app.
///
/// They are read from the app's bundle, which can wait without end on a volume that waits for
/// the user's answer, and they are asked for as capture starts. So the read is bounded
/// (`SystemCallThreads`), and the last answer about each app is kept where it outlasts the
/// process: an app that does not answer in time is taken with what it last declared, and an
/// exclusion never loses an app's counterparts because its bundle was slow. An answer that
/// changes what is known bumps `revision` and posts `didChangeNotification` on the main
/// thread, so the recorders take the exclusions in again while they run.
nonisolated final class AppCounterparts: Sendable {
    static let shared = AppCounterparts(defaults: .standard, read: { bundleID in
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return [] }
        return Bundle(url: url)?.object(forInfoDictionaryKey: "LSCounterpartIdentifiers") as? [String] ?? []
    })

    nonisolated static let didChangeNotification = Notification.Name("AppCounterpartsDidChange")

    private static let defaultsKey = "AppCounterparts"

    private nonisolated(unsafe) let defaults: UserDefaults
    private let read: @Sendable (String) -> [String]
    private let calls: SystemCallThreads
    /// The last answer about each app, by bundle identifier in lower case.
    private let known: Mutex<[String: [String]]>
    private let changes = Atomic<Int>(0)

    /// - Parameters:
    ///   - defaults: Where the answers are kept between launches.
    ///   - read: Reads an app's counterparts from its bundle; it can wait without end.
    init(defaults: UserDefaults, read: @escaping @Sendable (String) -> [String], patience: Duration = .milliseconds(500)) {
        self.defaults = defaults
        self.read = read
        calls = SystemCallThreads(label: "App counterparts", width: .max, patience: patience)
        known = Mutex(defaults.dictionary(forKey: Self.defaultsKey) as? [String: [String]] ?? [:])
    }

    /// Bumped by every answer that changes what is known.
    var revision: Int { changes.load(ordering: .relaxed) }

    /// The app's counterparts as its bundle declares them, or as it last declared them when
    /// it does not answer in time.
    func counterparts(of bundleID: String) -> [String] {
        let key = bundleID.lowercased()
        let read = read
        let answer = calls.runWaiting(key, group: key, late: { [weak self] in self?.learn($0, about: key) }) { read(bundleID) }
        if let answer {
            learn(answer, about: key)
            return answer
        }
        guard let last = known.withLock({ $0[key] }) else {
            Logger(subsystem: "Import", category: "AppCounterparts").error(
                "No answer about the counterparts of \(bundleID, privacy: .public), and none known: excluded without them until it answers"
            )
            return []
        }
        return last
    }

    private func learn(_ counterparts: [String], about key: String) {
        let isNew = known.withLock { known in
            guard known[key] != counterparts else { return false }
            known[key] = counterparts
            defaults.set(known, forKey: Self.defaultsKey)
            return true
        }
        guard isNew else { return }
        changes.add(1, ordering: .relaxed)
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: self)
        }
    }
}
