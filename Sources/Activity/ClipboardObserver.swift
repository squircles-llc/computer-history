import Foundation

/// The pasteboard announces nothing. Only a change between two looks in the same
/// recording interval is evidence of a copy in that interval.
///
/// Nor does it say which app copied. The copy was made in one of the apps that were in
/// front between the two looks: when that is one app the copy is its own, and when one of
/// them is excluded, or is this app, the copy may be that app's and is not read.
@MainActor final class ClipboardObserver {
    private let changeCount: @MainActor () -> Int
    private let read: @MainActor (_ apps: Set<String>) -> InputEvent?
    private let isOwnAppInFront: @MainActor () -> Bool
    private let frontApp: @MainActor () -> String?
    private var excluded = ExcludedApps.none
    private var lastCount: Int?
    /// The apps that were in front since the last look, by bundle identifier.
    private var apps: Set<String> = []
    /// Whether this app, or an app that cannot be named, was in front since the last look.
    private var wasOwnAppInFront = false

    /// - Parameters:
    ///   - read: What is on the pasteboard, as a copy made in one of `apps`.
    ///   - isOwnAppInFront: Whether this app is in front. What is copied in it is its own
    ///     and no part of the record.
    ///   - frontApp: The bundle identifier of the app in front.
    init(
        changeCount: @escaping @MainActor () -> Int, read: @escaping @MainActor (_ apps: Set<String>) -> InputEvent?,
        isOwnAppInFront: @escaping @MainActor () -> Bool = { false }, frontApp: @escaping @MainActor () -> String? = { nil }
    ) {
        self.changeCount = changeCount
        self.read = read
        self.isOwnAppInFront = isOwnAppInFront
        self.frontApp = frontApp
    }

    func start(excluding excluded: ExcludedApps = .none) {
        // A change count spanning two exclusion lists cannot identify who copied.
        guard lastCount == nil || self.excluded.identifiers != excluded.identifiers else { return }
        self.excluded = excluded
        lastCount = changeCount()
        look()
    }

    func stop() {
        lastCount = nil
    }

    /// Another app came to the front, or this one did.
    func frontAppChanged() {
        guard lastCount != nil else { return }
        note()
    }

    func poll() -> InputEvent? {
        guard let previous = lastCount else { return nil }
        let count = changeCount()
        lastCount = count
        note()
        let apps = self.apps, wasOwnAppInFront = self.wasOwnAppInFront
        look()
        guard count != previous, !wasOwnAppInFront, !apps.contains(where: excluded.isExcluded) else { return nil }
        return read(apps)
    }

    /// Starts the time until the next look with the app in front now.
    private func look() {
        apps = []
        wasOwnAppInFront = false
        note()
    }

    private func note() {
        if isOwnAppInFront() { wasOwnAppInFront = true }
        if let app = frontApp() { apps.insert(app) }
    }
}
