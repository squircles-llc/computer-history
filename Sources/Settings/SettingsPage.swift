import AppKit

/// A place in Settings: a pane, or a row of a pane.
nonisolated struct SettingsDestination: Hashable, Sendable {
    let page: SettingsPage.ID
    var row: String?

    init(_ page: SettingsPage.ID, row: String? = nil) {
        self.page = page
        self.row = row
    }
}

/// One pane of Settings as data: its groups and their rows, each with a title, the words it
/// is found by and an identifier. The sidebar, the pane's views, search, navigation and the
/// tests all read this.
struct SettingsPage {
    nonisolated enum ID: String, CaseIterable, Sendable {
        case general, screen, storage, search, devices, permissions, shortcuts
    }

    /// What a row holds besides its title and note.
    enum Control {
        /// Text only.
        case none
        case toggle(isOn: () -> Bool, set: (Bool, NSView) -> Void)
        /// A pop-up button; `select` is given the choice and what puts the former one back.
        case popUp(options: [String], selection: () -> Int, select: (Int, NSView, @escaping () -> Void) -> Void)
        /// A value the app reads, shown at the trailing edge.
        case value(() async -> String)
        case button(title: String, isDestructive: Bool, action: (NSView) -> Void)
        /// A shortcut, recorded in place, with a button that restores the default.
        case shortcut(get: () -> Shortcut?, set: (Shortcut?) -> Void, default: Shortcut)
        /// A text the user gives; `commit` stores it.
        case textField(value: String, placeholder: String, commit: (String) async -> Void)
        /// A state the app reads, with a button to change it.
        case status(() -> Status, action: () -> Void)
        /// A view of the app's own under the title.
        case view(() -> NSView)
    }

    /// Whether something is as it should be, in a word, and the button that changes it.
    struct Status: Equatable {
        var isGood: Bool
        var text: String
        var buttonTitle: String
    }

    struct Row {
        /// Unique among all rows of Settings: the pane's identifier, a period, and a name.
        let id: String
        let title: String
        /// What a search result calls the row, when its title is a sentence or a value: a
        /// few words in title case, as a pane's name.
        var searchTitle: String?
        /// Whether search finds the row. A row that only informs is not a result.
        var isSearchable = true
        /// What is said under the title, read again whenever the row is.
        var note: () -> String?
        /// Other words the row is found by.
        var keywords: [String]
        /// Whether the title is set in a fixed-width font and can be selected, as for a command.
        var isCode = false
        /// A symbol in front of the title, that is not a state's, with its colour; without one,
        /// the symbol has its own colours (its multicolour rendering).
        var symbol: (name: String, color: NSColor?)?
        /// What the title's help tag says.
        var toolTip: String?
        /// Whether the note comes and goes while the row is shown. A note that is always
        /// there, or never, needs no word here.
        var noteVaries = false
        /// A button under the note, shown while the note says something: where the user
        /// corrects what the note tells of.
        var noteButton: (title: () -> String, action: () -> Void)?
        /// Whether the row's control can be used now. It keeps its value while it cannot.
        var isEnabled: () -> Bool = { true }
        var control: Control

        init(
            _ id: String, _ title: String, searchTitle: String? = nil, note: @autoclosure @escaping () -> String? = nil, keywords: [String] = [],
            control: Control = .none
        ) {
            self.id = id
            self.title = title
            self.searchTitle = searchTitle
            self.note = note
            self.keywords = keywords
            self.control = control
        }
    }

    /// An app that can be left out of recordings.
    nonisolated struct Application: Sendable, Equatable {
        let bundleID: String
        let name: String
    }

    /// The apps that can be excluded, read away from the main thread, and which of them are.
    struct ApplicationList {
        var load: () async -> [Application]
        var isExcluded: (String) -> Bool
        var setExcluded: (String, Bool) -> Void
        /// Where the rows take their icons from, drawn at the size shown.
        var icons: AppCatalog
        /// The words of the list's own controls, and the language its search works in.
        var strings: SettingsStrings
    }

    /// Things on a list that the user takes off it: rows that are selected, several at
    /// once, and removed.
    struct RemovableList {
        struct Item {
            /// The identifier of the item's row, unique among all rows of Settings.
            let id: String
            let title: String
            /// Other words the item is found by.
            var keywords: [String] = []
            var icon: (() -> NSImage)?
        }

        /// The items now, in the order shown.
        var items: () -> [Item]
        /// Takes the items of these rows off the list.
        var remove: ([String]) -> Void
        /// Whether the list can be changed now. It keeps its items while it cannot.
        var isEnabled: () -> Bool
        /// What the list says while it has no items.
        var empty: String
        /// The words of the list's own buttons.
        var strings: SettingsStrings
    }

    enum Content {
        case rows([Row])
        /// Rows read when the pane is shown. `empty` is said when there are none; without it
        /// the group is not shown then.
        case loaded(() async -> [Row], empty: String?)
        /// The list of apps to exclude, one row each, in a table that reuses its rows.
        case applications(ApplicationList)
        /// A list whose rows are selected and removed.
        case removable(RemovableList)
    }

    struct Group {
        let id: String
        var title: String?
        var footer: String?
        var content: Content
    }

    let id: ID
    let title: String
    let symbolName: String
    /// Other words the pane is found by.
    var keywords: [String] = []
    var groups: [Group]
    /// The notices after which the pane's rows are read again, besides a change of the settings.
    var refreshes: [(name: Notification.Name, object: AnyObject?)] = []
    /// Called each time the pane is about to be shown.
    var willAppear: () -> Void = {}

    /// The identifier of the row of an app in the list of apps to exclude.
    nonisolated static func applicationRowID(_ bundleID: String) -> String { "screen.exclude." + bundleID }
}

/// A view of the app's own in a row that does work only while its pane is shown.
protocol SettingsRowContent: NSView {
    func paneWillAppear()
    func paneDidDisappear()
}
