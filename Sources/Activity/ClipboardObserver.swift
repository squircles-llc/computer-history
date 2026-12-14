import Foundation

/// The pasteboard announces nothing. Only a change between two looks in the same
/// recording interval is evidence of a copy in that interval.
@MainActor final class ClipboardObserver {
    private let changeCount: @MainActor () -> Int
    private let read: @MainActor () -> InputEvent?
    private let isOwnAppInFront: @MainActor () -> Bool
    private var excludedBundleIDs: Set<String> = []
    private var lastCount: Int?

    /// - Parameter isOwnAppInFront: Whether this app is in front. What is copied in it is
    ///   its own and no part of the record.
    init(
        changeCount: @escaping @MainActor () -> Int, read: @escaping @MainActor () -> InputEvent?,
        isOwnAppInFront: @escaping @MainActor () -> Bool = { false }
    ) {
        self.changeCount = changeCount
        self.read = read
        self.isOwnAppInFront = isOwnAppInFront
    }

    func start(excluding excludedBundleIDs: Set<String> = []) {
        // A change count spanning two exclusion lists cannot identify who copied.
        guard lastCount == nil || self.excludedBundleIDs != excludedBundleIDs else { return }
        self.excludedBundleIDs = excludedBundleIDs
        lastCount = changeCount()
    }

    func stop() {
        lastCount = nil
    }

    func poll() -> InputEvent? {
        guard let previous = lastCount else { return nil }
        let count = changeCount()
        lastCount = count
        guard count != previous, !isOwnAppInFront() else { return nil }
        return read()
    }
}
