import AppKit

extension SettingsCatalog {
    /// The example and description at the head of each recording pane.
    func about(_ id: String, _ preview: @escaping () -> SettingsPreview, _ text: String) -> SettingsPage.Group {
        var row = SettingsPage.Row(id, text)
        // It says something and sets nothing: the page is found by its words.
        row.isSearchable = false
        return SettingsPage.Group(id: id, preview: preview, content: .rows([row]))
    }

    /// The switch of a source of recording, which stops it at once while it is off.
    func recordingSwitch(_ source: RecordingSwitch, id: String, title: String, note: String? = nil, keywords: [String] = []) -> SettingsPage.Row {
        let preferences = services.preferences
        return SettingsPage.Row(
            id, title, note: note, keywords: keywords,
            control: .toggle(isOn: { preferences.records(source) }) { isOn, _ in preferences.setRecords(source, isOn) }
        )
    }

    /// A group of the permissions a source needs, under the heading System Settings gives them.
    func permissionsGroup(on page: SettingsPage.ID, _ permissions: [Permission]) -> SettingsPage.Group {
        SettingsPage.Group(
            id: Self.permissionsGroupID(on: page), title: strings(.init("Permissions", comment: "In Settings: the title of the group of the permissions of macOS that a page’s source of recording needs.")),
            content: .rows(permissions.map { permissionRow($0, id: Self.permissionRowID($0, on: page)) })
        )
    }

    /// The rows of a switch whose feature reaches the user only by notification (the pause
    /// reminder, the suggestion to record audio), with the Notifications permission's row
    /// under it. One rule for every state of the permission:
    /// - not decided: the switch is usable; turning it on has the system ask at once, while
    ///   the user is looking at it, and the feature asks again at its first use otherwise
    ///   (both switches are on from the start, so most users never turn one on);
    /// - refused: the switch, and what belongs to it (`notificationsAreUsable`), are dimmed and keep their
    ///   values; the permission's row says why and opens System Settings;
    /// - allowed, also without banners on the desktop: usable. A quiet notification still
    ///   lands in Notification Center, and the permission's row says it is not shown.
    /// The page follows each change of the permission as it comes (`permissionsDidChange`).
    func notificationRows(for row: SettingsPage.Row) -> [SettingsPage.Row] {
        let monitor = services.permissions
        var toggle = row
        toggle.isEnabled = notificationsAreUsable
        if case .toggle(let isOn, let set) = row.control {
            toggle.control = .toggle(isOn: isOn) { value, view in
                set(value, view)
                if value, monitor.state(of: .notifications) == .notDecided { Task { await monitor.ask(.notifications) } }
            }
        }
        return [toggle, permissionRow(.notifications, id: "\(row.id).\(Permission.notifications.rawValue)")]
    }

    /// Whether a switch of `notificationRows(for:)`, and what belongs to it, can be changed.
    var notificationsAreUsable: () -> Bool {
        { [monitor = services.permissions] in monitor.state(of: .notifications) != .refused }
    }

    private static func permissionsGroupID(on page: SettingsPage.ID) -> String { "\(page.rawValue).permissions" }

    /// The identifier of a permission's row in the group of the permissions of a page.
    private static func permissionRowID(_ permission: Permission, on page: SettingsPage.ID) -> String {
        "\(permissionsGroupID(on: page)).\(permission.rawValue)"
    }

    /// A permission's row: its name in System Settings, what it is for, whether it is
    /// allowed, and, while it is not, the button that asks for it or opens where it is given.
    /// It is on the page of the source that needs it, and the same permission on two pages
    /// is the same row in each.
    func permissionRow(_ permission: Permission, id: String) -> SettingsPage.Row {
        let monitor = services.permissions, ask = services.settingsSystem.ask
        let s = strings
        var row = SettingsPage.Row(
            id, permission.settingsPlace,
            note: LocalizedText.sentences([permission.purpose, permission.advice(in: monitor.state(of: permission))].compactMap { $0 }),
            keywords: permissionKeywords(permission),
            control: .state {
                switch monitor.state(of: permission) {
                case .unknown: return SettingsPage.State(value: s(.init("Checking…", comment: "While waiting for a permission or checking the progress of search preparation.")))
                case .allowed:
                    return SettingsPage.State(value: s(.init("Allowed", comment: "In Settings: beside a permission’s name, when the user has given it.")))
                case .limited:
                    // Allowed, but not shown as they arrive: the button opens the app's page in
                    // Notifications, where they are shown on the desktop.
                    return SettingsPage.State(
                        value: s(.init("Allowed", comment: "In Settings: beside a permission’s name, when the user has given it.")),
                        actions: [SettingsPage.Action(title: s(.init("notifications.options", defaultValue: "Options…", comment: "In Settings: a button beside Notifications while they are allowed but not shown on the desktop; it opens the app’s page in the Notifications settings, as the Options menu of a notification does."))) { _ in Task { await monitor.allow(permission) } }]
                    )
                case .refused:
                    return SettingsPage.State(
                        symbol: ("exclamationmark.triangle.fill", .systemOrange),
                        value: s(.init("Not Allowed", comment: "In Settings: beside a permission’s name, when the user has not given it.")),
                        actions: [Self.allow(permission, monitor: monitor, ask: ask, strings: s)]
                    )
                case .notDecided:
                    return SettingsPage.State(
                        value: s(.init("Not Asked", comment: "In Settings: beside a permission’s name, when macOS has not asked the user about it yet.")),
                        actions: [Self.allow(permission, monitor: monitor, ask: ask, strings: s)]
                    )
                }
            }
        )
        // Notifications that are not shown on the desktop are said only while they are not.
        row.noteVaries = true
        return row
    }

    /// The words a permission's row is found by.
    private func permissionKeywords(_ permission: Permission) -> [String] {
        let k = strings.words
        return switch permission {
        case .screenRecording: k(.init("privacy, security, access, allow, permission, capture, screenshot, screen", comment: "Search words for the Screen Recording permission in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
        case .accessibility: k(.init("privacy, security, access, allow, permission, keyboard, typing, clicks, accessibility", comment: "Search words for the Accessibility permission in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
        case .microphone: k(.init("privacy, security, access, allow, permission, mic, audio, sound, voice", comment: "Search words for the Microphone permission in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
        case .systemAudio: k(.init("privacy, security, access, allow, permission, sound, audio, speaker", comment: "Search words for the System Audio Recording permission in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
        case .fullDiskAccess: k(.init("privacy, security, access, allow, permission, files, folders, devices", comment: "Search words for the Full Disk Access permission in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
        case .contacts: k(.init("privacy, security, access, allow, permission, people, names, address book", comment: "Search words for the Contacts permission in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
        case .notifications: k(.init("privacy, security, access, allow, permission, alerts, banner, reminder", comment: "Search words for the Notifications permission in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))
        }
    }

    /// The pane and row where a permission is given: the first page of a source that needs it.
    static func destination(of permission: Permission) -> SettingsDestination {
        switch permission {
        case .screenRecording: destination(of: [permission], on: .screen)
        case .accessibility: destination(of: [permission], on: .appsAndWindows)
        case .microphone, .systemAudio: destination(of: [permission], on: .audio)
        case .fullDiskAccess: destination(of: [permission], on: .otherDevices)
        case .contacts: SettingsDestination(.search, row: "search.people.\(permission.rawValue)")
        case .notifications: SettingsDestination(.general, row: "general.reminder.\(permission.rawValue)")
        }
    }

    /// The rows of permissions in the group of the permissions of a source's page.
    static func destination(of permissions: [Permission], on page: SettingsPage.ID) -> SettingsDestination {
        SettingsDestination(page, rows: permissions.map { permissionRowID($0, on: page) })
    }

    /// Allowing shows the system's request where it still shows one, else the list in
    /// System Settings.
    private static func allow(_ permission: Permission, monitor: PermissionMonitor, ask: @escaping SettingsSystem.Ask, strings s: SettingsStrings) -> SettingsPage.Action {
        SettingsPage.Action(title: s(.init("Allow…", comment: "In Settings: a button beside a permission that is not given, which asks for it or opens where it is given."))) { view in
            // The system has no request for Full Disk Access: the user adds the app to a list,
            // so the steps are said before the list opens.
            guard permission == .fullDiskAccess, let window = view.window else {
                Task { await monitor.allow(permission) }
                return
            }
            let alert = NSAlert()
            alert.messageText = s(.init("Allow Full Disk Access in System Settings", comment: "The title of the alert shown before System Settings opens where Full Disk Access is given."))
            alert.informativeText = Permission.fullDiskAccessSteps
            alert.addButton(withTitle: s(.init("Open System Settings", comment: "The button of an alert that opens System Settings where a permission is given.")))
            alert.addButton(withTitle: s(.cancel))
            Task { if await ask(alert, window) == .alertFirstButtonReturn { await monitor.allow(permission) } }
        }
    }
}
