import CoreGraphics
import Foundation

/// A question about other apps that the Accessibility API answers. The app asks it of its
/// accessibility process (`AccessibilityReader`), which makes the requests; the app itself
/// makes none.
nonisolated enum AccessibilityQuestion: Codable, Sendable, Equatable {
    /// Whether the accessibility process may use the Accessibility API.
    case permission
    /// What is at a point of the screen, in global display coordinates with a top-left origin.
    /// - Parameter excluded: The processes of the apps that are not recorded. Of an element
    ///   of one of them nothing is read, and the answer is `excluded`.
    case element(x: Double, y: Double, excluded: [pid_t] = [])
    /// The element that has the keyboard, with the text selected in it when
    /// `readsSelection` is set.
    /// - Parameter excluded: As for `element`.
    case focus(readsSelection: Bool, excluded: [pid_t] = [])
    /// What tells the focused window of a process from its other windows, and the page it
    /// shows from the next. The page is searched for in a window that says no document.
    case focusedWindow(process: pid_t)
    /// The text of the focused window of a process. With `asksForTree`, the process is
    /// first asked to build the tree of its content.
    case windowContent(process: pid_t, asksForTree: Bool)
    /// The file and the web page that the focused window of a process shows.
    /// - Parameter observation: The number of the asker's uninterrupted observation. Where
    ///   a page was found is kept only within one.
    case windowDocument(process: pid_t, observation: Int)
    /// The notifications a process shows.
    case notifications(process: pid_t)
    /// Presses the button of a process's windows whose name is `button` or begins with it,
    /// as a click on it does. The only question that acts on another app: it opens a list
    /// of System Settings that no link opens (`SystemSettingsRow`).
    case press(process: pid_t, button: String)

    /// The processes named by a question about who has the keyboard and nothing more: one
    /// for every key the user presses. `nil` for every other question. The accessibility
    /// process answers the questions of this kind that wait together from one reading
    /// (`AccessibilityService`), and refuses none of them for being busy.
    var keyboardExclusion: [pid_t]? {
        if case .focus(false, let excluded) = self { excluded } else { nil }
    }

    /// Whether the answer takes the reading of many elements. The accessibility process
    /// works on few such questions at a time, and on them apart from the others, so that
    /// a question about the keyboard never waits for the reading of a window.
    var isLong: Bool {
        switch self {
        case .focusedWindow, .windowContent, .windowDocument: true
        // The notifications have a short time of their own, and an image waits for them.
        case .permission, .element, .focus, .notifications, .press: false
        }
    }
}
