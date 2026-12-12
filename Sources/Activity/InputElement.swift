/// What was under the pointer at a click, as far as the app there tells.
nonisolated struct InputElement: Encodable, Sendable {
    var role: String?
    var subrole: String?
    var title: String?
    var identifier: String?
    /// The app the element belongs to, by its identifier beside its name.
    var bundleID: String?
    var applicationName: String?
    /// The title of the window the element is in.
    var window: String?
    /// Whether the window is a private browser window, or may be one; a click there is not
    /// recorded, so this is never stored.
    var isInPrivateWindow = false

    private enum CodingKeys: String, CodingKey {
        case role, subrole, title, identifier, bundleID, applicationName, window
    }
}
