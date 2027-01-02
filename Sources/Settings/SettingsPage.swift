import AppKit

/// A place in Settings: a pane, a row of a pane, or a page that a row of a pane opens.
nonisolated struct SettingsDestination: Hashable, Sendable {
    let page: SettingsPage.ID
    /// The rows pointed at: scrolled to, the first, and marked for a moment, each.
    var rows: [String]
    var subpage: SettingsSubpage?

    init(_ page: SettingsPage.ID, row: String? = nil, subpage: SettingsSubpage? = nil) {
        self.init(page, rows: row.map { [$0] } ?? [], subpage: subpage)
    }

    init(_ page: SettingsPage.ID, rows: [String], subpage: SettingsSubpage? = nil) {
        self.page = page
        self.rows = rows
        self.subpage = subpage
    }

    /// The row pointed at, the first when there are several.
    var row: String? {
        get { rows.first }
        set { rows = newValue.map { [$0] } ?? [] }
    }
}

/// A page that a row of a pane opens, one level in, as a row with a chevron does in System
/// Settings: the list of other devices, the apps that Audio does not suggest recording for,
/// the acknowledgments of About, one of their components, and one licence of a component.
nonisolated enum SettingsSubpage: Hashable, Sendable {
    case devices
    case audioNotSuggested
    case acknowledgments
    /// A component, by its identifier.
    case component(String)
    /// A component's licence, as that component's notice.
    case license(component: String, license: String)

    /// The pane the page is in, which the sidebar shows selected.
    var page: SettingsPage.ID {
        switch self {
        case .devices: .otherDevices
        case .audioNotSuggested: .audio
        case .acknowledgments, .component, .license: .about
        }
    }
}

/// One pane of Settings as data: its groups and their rows, each with a title, the words it
/// is found by and an identifier. The sidebar, the pane's views, search, navigation and the
/// tests all read this.
struct SettingsPage {
    nonisolated enum ID: String, CaseIterable, Sendable {
        case general, search, shortcuts
        case screen, windowText, audio, keyboardAndClicks, clipboard, nowPlaying, otherDevices
        case about
    }

    /// The parts of the sidebar, each under its heading.
    enum Section: CaseIterable {
        /// The panes of the app as a whole, under no heading.
        case app
        /// One pane for each source of what is recorded.
        case recording
        /// About the app, under its name.
        case about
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
        /// A failed edit stays in the field. The commit returns the reason to show under it.
        case textField(value: String, placeholder: String, commit: (String) async -> String?)
        /// What the app reads of something, with what can be done about it now.
        case state(() -> State)
        /// A page of its own, opened by the row, which has a chevron at its trailing edge;
        /// `value` is what the row says before the chevron.
        case subpage(SettingsSubpage, value: () -> String? = { nil })
        /// A website, as a link at the trailing edge.
        case link(URL)
        /// Work in progress, as System Settings shows it: in place of the title, what the
        /// work is doing ("Preparing…"); the note under it; and, while its end can be told,
        /// a bar under them across the row (`fraction`, 0 to 1). The title is the row's
        /// name in search.
        case progress(() -> (text: String, fraction: Double?))
        /// A view of the app's own under the title.
        case view(() -> NSView)
        /// A choice between looks, each shown as a picture with its name under it, side by
        /// side under the title across the row.
        case pictures([Picture], selection: () -> Int, select: (Int) -> Void)
    }

    /// One look of a choice between pictures.
    struct Picture {
        /// What comes after the row's identifier and a period in the identifier of the look's button.
        var id: String
        var title: String
        /// The picture at the size it is drawn for, which is its frame's; the row scales
        /// it as a whole. It is made only when the pane is opened.
        var make: () -> NSView
    }

    /// What a row shows of something the app reads, at the trailing edge and in this order:
    /// a symbol that asks for attention, a value in words, how far work has come, and the
    /// buttons that act on it now. A part that is `nil` or empty is not shown.
    struct State {
        var showsWarning = false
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
        /// Work whose end cannot be told, with what VoiceOver reads for it: "Preparing".
        case spinning(label: String)
    }

    /// A button of a row's state.
    struct Action {
        var title: String
        var isDestructive = false
        /// A button that is there but cannot be used yet is dimmed, so that nothing moves
        /// when it can.
        var isEnabled = true
        var perform: (NSView) -> Void
    }

    struct Row {
        /// A symbol aligned with the first line or a square icon beside the whole label.
        enum Image {
            case symbol(String)
            case icon(() -> NSImage?)
        }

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
        /// An icon or symbol before the title, made only when the pane is opened.
        var image: Image?
        /// What the title's help tag says.
        var toolTip: String?
        /// Whether the note comes and goes while the row is shown. A note that is always
        /// there, or never, needs no word here.
        var noteVaries = false
        /// Whether the row's control can be used now. It keeps its value while it cannot.
        var isEnabled: () -> Bool = { true }
        /// Whether the row is shown now: a row that says something only while it holds.
        var isShown: () -> Bool = { true }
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
        /// What search shows for an app that is not on the list, by the app's name, such as
        /// Exclude “Safari”…; the result opens the sheet with the app selected. `nil` for a
        /// list whose other apps search does not find.
        var addTitle: ((String) -> String)?
        /// What is being done about an app on the list, shown in its row with a spinner; `nil`
        /// for nothing.
        var activity: (String) -> String? = { _ in nil }
        /// Called with the window and the apps after apps were put on the list from the sheet.
        var didAdd: ((NSWindow, [String]) -> Void)?
        /// Shows the sheet's alerts.
        var ask: SettingsSystem.Ask = SettingsSystem.sheet
        /// Where the names and icons of apps come from, and every app there is.
        var icons: AppCatalog
        /// The words of the list's own controls, and the language its search works in.
        var strings: SettingsStrings
        /// The list's name where the group's title names more than the list, as when the
        /// list follows the switch it belongs to; VoiceOver reads it.
        var title: String?

        /// The same choices are available to search, the sheet, and the file panel.
        /// Keep the spelling macOS gave the identifier for the preference and Undo.
        struct Additions {
            var accepted: [AppCatalog.Application] = []
            var alreadyListed: [String] = []
            var ownName: String?
        }

        func additions(_ applications: [AppCatalog.Application]) -> Additions {
            let own = Bundle.main.bundleIdentifier?.lowercased()
            let known = chosen().appIdentifiers
            var seen = Set<String>()
            var result = Additions()
            for app in applications {
                let id = app.bundleID.lowercased()
                guard !id.isEmpty, seen.insert(id).inserted else { continue }
                if id == own { result.ownName = app.name }
                else if known.contains(id) { result.alreadyListed.append(app.name) }
                else { result.accepted.append(app) }
            }
            return result
        }

        /// What marks the identifier of a search result that adds an app, after the list's
        /// identifier; a bundle identifier holds no colon.
        static let addCommand = ".add:"

        /// The list's own identifier: its row prefix without the last dot.
        var id: String { String(rowPrefix.dropLast()) }

        /// The identifier of the search result that adds an app.
        func addRowID(_ bundleID: String) -> String { id + Self.addCommand + bundleID }

        /// The app that a search result's row identifier adds; `nil` for any other row.
        func added(byRowID row: String) -> String? {
            row.hasPrefix(id + Self.addCommand) ? String(row.dropFirst(id.count + Self.addCommand.count)) : nil
        }
    }

    enum Content {
        case rows([Row])
        /// A view of the app's own, on no plate: the head of a pane.
        case header(() -> NSView)
        /// A failed read can offer to reload the group. No rows hides the group.
        case loaded((_ reload: @escaping () -> Void) async -> [Row])
        /// A list of the apps the user chose, with the buttons that add and remove; `above`
        /// are rows in the same plate before it, such as the switch the list belongs to.
        case apps(AppList, above: [Row] = [])

        /// The rows declared in the group, whatever else it shows.
        var declaredRows: [Row] {
            switch self {
            case .rows(let rows): rows
            case .apps(_, let above): above
            case .loaded, .header: []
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
        /// A noninteractive example at the top of the plate, above its controls.
        var preview: (() -> SettingsPreview)?
        var content: Content
        /// Words a group is found by under its own title, as a pane is: for a list that is a
        /// place of its own within its pane. Without them search finds only its rows.
        var keywords: [String]?
    }

    let id: ID
    let title: String
    let symbolName: String
    var section: Section = .app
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
