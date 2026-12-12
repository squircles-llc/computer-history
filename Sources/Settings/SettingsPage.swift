import AppKit
import KeyboardShortcuts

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
        case general, audio, storage, search, devices, permissions, shortcuts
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
        /// A global shortcut, recorded in place, with a button that restores the default;
        /// `changed` is called after either changes it.
        case shortcut(KeyboardShortcuts.Name, changed: () -> Void)
        /// A text the user gives, shown as a value until it is clicked; `commit` stores it.
        case textField(value: String, placeholder: String, commit: (String) async -> Void)
        /// What the app reads of something, with what can be done about it now.
        case state(() -> State)
        /// Work in progress, as System Settings shows it: in place of the title, what the
        /// work is doing ("Preparing…"); the note under it; and, while its end can be told,
        /// a bar under them across the row (`fraction`, 0 to 1). The title is the row's
        /// name in search.
        case progress(() -> (text: String, fraction: Double?))
        /// A view of the app's own under the title.
        case view(() -> NSView)
    }

    /// What a row shows of something the app reads, at the trailing edge and in this order:
    /// a symbol that asks for attention, a value in words, how far work has come, and the
    /// buttons that act on it now. A part that is `nil` or empty is not shown.
    struct State {
        /// Without a colour, the symbol has its own colours (its multicolour rendering).
        var symbol: (name: String, color: NSColor?)?
        var value: String?
        var progress: Progress?
        /// Why the state is as it is, shown in a popover from the symbol or the circle.
        var reason: Reason?
        var actions: [Action] = []
    }

    /// Why a state is as it is (a download failed, or waits): shown in a popover from the
    /// state's symbol or circle rather than in the note, which says only what the row is.
    struct Reason {
        /// What the symbol or circle stands for, for VoiceOver and its help tag: "Download Failed".
        var label: String
        /// One or two short sentences.
        var text: String
    }

    /// How far work has come.
    enum Progress: Equatable {
        /// A circle that fills, for one thing being fetched: 0 to 1.
        case circle(Double)
        /// The circle of a fetch that waits: frozen where it stopped, and grey.
        case paused(Double)
        /// Work whose end cannot be told.
        case spinning
    }

    /// A button of a row's state.
    struct Action {
        var title: String
        var isDestructive = false
        var perform: (NSView) -> Void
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

    /// A list of apps the user chose: the pane shows the chosen apps, and a sheet adds
    /// others to them.
    struct AppList {
        /// What comes before an app's bundle identifier in the identifier of its row.
        var rowPrefix: String
        /// The chosen apps now, by bundle identifier.
        var chosen: () -> Set<String>
        var add: ([String]) -> Void
        var remove: ([String]) -> Void
        /// Whether the list can be changed now. It keeps its apps while it cannot.
        var isEnabled: () -> Bool
        /// What the list says while it has no apps.
        var empty: String
        /// What the sheet that adds apps says to select.
        var prompt: String
        /// Whether search finds the apps that are not on the list, and leads to the list.
        var findsOtherApps = false
        /// Where the names and icons of apps come from, and every app there is.
        var icons: AppCatalog
        /// The words of the list's own controls, and the language its search works in.
        var strings: SettingsStrings
        /// The list's name where the group's title names more than the list, as when the
        /// list follows the switch it belongs to; VoiceOver reads it.
        var title: String?
    }

    enum Content {
        case rows([Row])
        /// Rows read when the pane is shown. `empty` is said when there are none; without it
        /// the group is not shown then.
        case loaded(() async -> [Row], empty: String?)
        /// A list of the apps the user chose, with the buttons that add and remove; `above`
        /// are rows in the same plate before it, such as the switch the list belongs to.
        case apps(AppList, above: [Row] = [])

        /// The rows declared in the group, whatever else it shows.
        var declaredRows: [Row] {
            switch self {
            case .rows(let rows): rows
            case .apps(_, let above): above
            case .loaded: []
            }
        }
    }

    struct Group {
        let id: String
        var title: String?
        /// What the group is for, between its title and its rows: for a list, and for a
        /// group that can grow long.
        var description: String?
        /// A note under a short group, read after its rows.
        var footer: String?
        var content: Content
        /// Words a group is found by under its own title, as a pane is: for a list that is a
        /// place of its own within its pane. Without them search finds only its rows.
        var keywords: [String]?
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
    /// Called each time the pane is no longer shown.
    var didDisappear: () -> Void = {}
}

/// A view of the app's own in a row that does work only while its pane is shown.
protocol SettingsRowContent: NSView {
    func paneWillAppear()
    func paneDidDisappear()
}
