import AppKit

/// One notification of the app, and the alert a click on its body opens: both made from
/// this one value by `Notices`, so that their words and their choices cannot differ.
///
/// A choice is named by an identifier. The notification's actions and the alert's buttons
/// each give the identifier of the choice they make; the code that sent the notice is told which
/// choice was made and where (`answer`).
struct Notice {
    /// A choice as one of the notification's actions.
    struct Action: Equatable {
        var choice: String
        var title: String
    }

    /// A button of the alert.
    struct Button: Equatable {
        enum Role: Equatable {
            /// The first button, chosen with Return.
            case `default`
            /// The button that changes nothing, chosen with Escape. It comes last.
            case cancel
            case other
        }

        var title: String
        var role: Role
        var choice: String
        /// The choice the button makes while the alert's checkbox is selected, when it differs.
        var choiceWhenChecked: String?
    }

    /// What the alert says and offers.
    struct Alert: Equatable {
        var message: String
        var informativeText: String
        /// The alert's checkbox, which changes what a button chooses; `nil` for none.
        var checkbox: String?
        /// In order, the default one first and the one that changes nothing last.
        var buttons: [Button]
        /// The alert's icon; `nil` for the app's own.
        var icon: NSImage?
    }

    /// Where a choice was made.
    enum Place: String, Sendable {
        case notification
        case alert
    }

    /// The notification's identifier: this notice's own, so that an answer to it is never
    /// taken for an answer to another of its category.
    var identifier: String
    /// The notification's category, which holds its actions: one for every notice of a kind.
    var category: String
    var title: String
    var body: String
    /// The notification's actions, in order.
    var actions: [Action]
    /// Whether the system says when the user closes the notification (`answer` with `nil`).
    var reportsClosing = false
    /// Whether the notification plays the system's sound when it arrives.
    var playsSound = false
    /// The alert, made when it opens, so that it says what holds then.
    var alert: @MainActor () async -> Alert
    /// Whether what the notice says is still true. A click on a notice that no longer holds
    /// opens nothing.
    var holds: @MainActor () -> Bool
    /// Told of the choice made, or of `nil` when the notification was closed.
    var answer: @MainActor (_ choice: String?, _ place: Place) -> Void
}
