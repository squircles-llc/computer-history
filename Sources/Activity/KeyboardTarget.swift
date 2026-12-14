/// Where the keys go now: the element that has the keyboard, as far as it matters to what
/// is recorded of a key.
nonisolated struct KeyboardTarget: Sendable, Equatable {
    /// Whether what is typed is a secret: the element is a password field.
    var isSecret = false
    /// Whether an element is known to have the keyboard. When none is, a key belongs to
    /// the app in front.
    var hasElement = false
    /// The app of that element; `nil` when its process names no app.
    var bundleID: String?

    /// The app a key is recorded under: the element's, which is not the app in front when
    /// a panel takes keys without coming to the front; the app in front when no element
    /// is known. An element whose process names no app gives none: the app in front is
    /// not known to be it.
    func app(orFront front: String?) -> String? {
        hasElement ? bundleID : front
    }
}
