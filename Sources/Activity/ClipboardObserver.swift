import Foundation

/// The pasteboard announces nothing. Only a change between two looks in the same
/// recording interval is evidence of a copy in that interval.
@MainActor final class ClipboardObserver {
    private let changeCount: @MainActor () -> Int
    private let read: @MainActor () -> InputEvent?
    private var excludedBundleIDs: Set<String> = []
    private var lastCount: Int?

    init(changeCount: @escaping @MainActor () -> Int, read: @escaping @MainActor () -> InputEvent?) {
        self.changeCount = changeCount
        self.read = read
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
        return count == previous ? nil : read()
    }
}
