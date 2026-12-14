/// What was under the pointer at a click, as far as the app there tells.
nonisolated struct InputElement: Encodable, Equatable, Sendable {
    var role: String?
    var subrole: String?
    var title: String?
    var identifier: String?
    /// The app the element belongs to, by its identifier beside its name.
    var bundleID: String?
    var applicationName: String?
    /// The title of the window the element is in.
    var window: String?
}
