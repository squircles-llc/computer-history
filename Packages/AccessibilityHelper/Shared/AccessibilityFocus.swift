import Foundation

/// The element that has the keyboard.
nonisolated struct AccessibilityFocus: Codable, Sendable, Equatable {
    /// The process the element belongs to; `nil` when the system does not tell.
    var process: pid_t?
    /// The bundle identifier of the app of that process, as the system's list of running
    /// apps names it: read by the accessibility process when it read the element. `nil`
    /// when the process is no running app.
    var bundleID: String?
    /// The element's subrole, which tells a password field (`secureTextFieldSubrole`).
    var subrole: String?
    var role: String?
    /// The text selected in the element, when it was asked for, up to
    /// `maximumSelectionLength`. It is not read from an element of the app itself.
    var selection: String?
    /// Whether the selection was longer than what is given of it.
    var isSelectionCut = false

    /// Whether the element says that it is a password field.
    var isPasswordField: Bool { subrole == Self.secureTextFieldSubrole }

    /// The subrole of a password field (`kAXSecureTextFieldSubrole`).
    static let secureTextFieldSubrole = "AXSecureTextField"
    /// A selection is given up to this length, which is far more than the app keeps of one
    /// (`SelectionStateSource.maximumLength`).
    static let maximumSelectionLength = 1_000_000
    /// And up to as many UTF-16 code units, so that a selection of characters that are
    /// many units each still fits a message.
    static let maximumSelectionUnits = 4_000_000
}
