import Foundation

/// The pasteboard announces nothing. Only a change between two looks in the same
/// recording interval is evidence of a copy in that interval.
@MainActor final class ClipboardObserver {
    private let changeCount: @MainActor () -> Int
    private let read: @MainActor (Date) -> InputEvent?
    private var excludedBundleIDs: Set<String> = []
    private var lastLook: (count: Int, date: Date)?

    init(changeCount: @escaping @MainActor () -> Int, read: @escaping @MainActor (Date) -> InputEvent?) {
        self.changeCount = changeCount
        self.read = read
    }

    func start(at date: Date, excluding excludedBundleIDs: Set<String> = []) {
        // A change count spanning two exclusion lists cannot identify who copied.
        guard lastLook == nil || self.excludedBundleIDs != excludedBundleIDs else { return }
        self.excludedBundleIDs = excludedBundleIDs
        lastLook = (changeCount(), date)
    }

    func stop() {
        lastLook = nil
    }

    func poll(at date: Date) -> InputEvent? {
        guard let previous = lastLook else { return nil }
        let count = changeCount()
        lastLook = (count, date)
        return count == previous.count ? nil : read(previous.date)
    }
}
