import Foundation
import OSLog

extension SettingsCatalog {
    var otherDevices: SettingsPage {
        let s = strings, k = strings.words, monitor = services.permissions
        return SettingsPage(
            id: .otherDevices, title: s(.init("Other Devices", comment: "The name of the Other Devices pane of Settings, which holds the settings of the activity macOS reports from the user’s other devices, in its sidebar and its window’s title.")),
            symbolName: "laptopcomputer.and.iphone", section: .recording,
            keywords: k(.init("iPhone, iPad, Mac, Apple Watch, import, Biome, activity", comment: "Search words for the Other Devices pane in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
            groups: [
                about("otherDevices.about", examples.otherDevices, s(.init("macOS reports what you do on your devices signed in to your Apple Account: the apps you use, what plays and when the screen is on.", comment: "In Settings, Other Devices: the line at the top of the pane that says what macOS reports of the user’s other devices."))),
                SettingsPage.Group(id: "otherDevices.switch", content: .rows([
                    recordingSwitch(.reportedActivity, id: "otherDevices.import", title: s(.init("Import Activity from Other Devices", comment: "In Settings, Other Devices: a switch that turns on and off the import of the activity macOS reports from the user’s other devices.")),
                                    keywords: k(.init("import, iPhone, iPad, Biome, sync", comment: "Search words for the switch Import Activity from Other Devices in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these."))),
                    SettingsPage.Row(
                        "otherDevices.devices", s(.init("Devices", comment: "In Settings, Other Devices: the row that opens the list of the user’s other devices, where each can be given a name.")),
                        keywords: k(.init("iPhone, iPad, Mac, Apple Watch, name, rename", comment: "Search words for the list of devices in Settings: other words a user may type to find it. Write words of your language that people would search for, separated by commas; they need not be translations of these.")),
                        control: .subpage(.devices)
                    ),
                ])),
                permissionsGroup(on: .otherDevices, [.fullDiskAccess]),
            ],
            refreshes: [(.permissionsDidChange, monitor)], willAppear: { monitor.check() }
        )
    }

    // MARK: - Devices

    /// The list of other devices, a page of Other Devices.
    var devices: SettingsPage {
        let library = services.library, apps = apps, monitor = services.permissions
        let s = strings
        return SettingsPage(
            id: .otherDevices, title: s(.init("Devices", comment: "In Settings, Other Devices: the row that opens the list of the user’s other devices, where each can be given a name.")),
            symbolName: "laptopcomputer.and.iphone", section: .recording,
            groups: [
                SettingsPage.Group(
                    id: "devices.list",
                    description: s(.init(
                        "macOS reports the activity of the devices signed in to your Apple Account, but not their names. Give each a name to tell them apart in a moment’s info.",
                        comment: "In Settings, Devices: the description over the list of the user’s other devices, each with a field for its name. A moment’s info is the panel that tells what was done at a moment of the recording."
                    )),
                    content: .loaded { retry in
                        let reported: [ReportedDevice]
                        do {
                            reported = try await library.reportedDevices()
                        } catch {
                            let reason = Self.deviceError(error, strings: s)
                            var row = SettingsPage.Row(
                                "devices.error", s(.init("The devices couldn’t be loaded.", comment: "In Settings, Devices: the list of devices couldn’t be read from the library.")),
                                note: reason,
                                control: .button(title: s(.init("settings.devices.tryAgain", defaultValue: "Try Again", comment: "In Settings, Devices: a button that reads the list of devices again after a failure.")), isDestructive: false) { _ in retry() }
                            )
                            row.isSearchable = false
                            return [row]
                        }
                        // This Mac has a hardware identifier and a name given by the system.
                        let others = reported.filter { $0.device.identifier == nil }
                        guard others.isEmpty else {
                            return Self.ordered(others).map { Self.row(for: $0, library: library, strings: s, apps: apps) }
                        }
                        let message = monitor.state(of: .fullDiskAccess) != .refused
                            ? s(.init("No other device’s activity has been reported.", comment: "In Settings, Devices: the list is empty and Full Disk Access hasn’t been refused."))
                            : s(.init(
                                "No other device’s activity has been reported. It is read with \(Permission.fullDiskAccess.settingsPlace) once you allow it.",
                                comment: "In Settings, Devices: what the list of devices shows when it is empty. The placeholder is the name of the Full Disk Access permission in System Settings."
                            ))
                        var row = SettingsPage.Row("devices.list.empty", message)
                        row.isSearchable = false
                        return [row]
                    }
                ),
            ],
            // A device's most used apps are named once their names are known.
            refreshes: [(AppCatalog.didChangeNotification, apps), (.permissionsDidChange, monitor), (.libraryDidDeleteRecordings, library)], willAppear: { monitor.check() }
        )
    }

    private static func deviceError(_ error: any Error, strings s: SettingsStrings) -> String {
        Logger(subsystem: "Settings", category: "SettingsCatalog").error("Could not read or update a device: \(String(describing: error))")
        // SQLite reports implementation details such as the SQL and table names.
        return error is SQLiteError || error is Library.DeviceNotFound ? s(Self.unexpectedError) : error.localizedDescription
    }

    /// The devices in the order of the pane: the one used most recently first, by the day
    /// of its latest record and no closer; among those of one day, the one with the most
    /// records first. The device's number in the library settles the rest, so that no two
    /// rows change places between two readings.
    static func ordered(_ devices: [ReportedDevice], calendar: Calendar = .current) -> [ReportedDevice] {
        devices.sorted { first, second in
            let days = (calendar.startOfDay(for: first.interval.end), calendar.startOfDay(for: second.interval.end))
            if days.0 != days.1 { return days.0 > days.1 }
            if first.recordCount != second.recordCount { return first.recordCount > second.recordCount }
            return first.device.id < second.device.id
        }
    }

    /// A device's row: what macOS says it is, and under it what tells it from another of
    /// its kind (the start of the identifier the system's sync gives it, its system's build,
    /// the days and number of records reported, the apps most used on it), with the name
    /// the user gives it at the trailing edge.
    private static func row(for reported: ReportedDevice, library: Library, strings s: SettingsStrings, apps: AppCatalog) -> SettingsPage.Row {
        let device = reported.device
        let kind = MomentDescription.platformName(device.platform)
        let interval = reported.interval
        let days = Calendar.current.isDate(interval.start, inSameDayAs: interval.end)
            ? interval.start.formatted(.dateTime.month(.abbreviated).day())
            : (interval.start..<interval.end).formatted(.interval.month(.abbreviated).day())
        let records = s(.init("\(reported.recordCount) records", comment: "In Settings, Devices: how many records of a device’s activity macOS reported."))
        let build = device.systemBuild.map { s(.init("Build \($0)", comment: "In Settings, Devices: the build of the system a device runs. The placeholder is the build’s identifier, such as 24C65.")) }
        let identifier = device.syncIdentifier.map { s(.init("ID \(String($0.prefix(8)))", comment: "In Settings, Devices: the first characters of the identifier macOS gives a device, which tells two devices of one kind apart. The placeholder is those characters, such as 2C554EC7.")) }
        // The apps the app has a name for; an identifier alone says nothing to the user.
        let applications = reported.applications.map { ($0, apps.name(for: $0)) }.filter { $0.0 != $0.1 }.prefix(2).map(\.1)
        let used = applications.isEmpty ? nil : s(.init("Most used: \(applications.formatted(.list(type: .and, width: .narrow)))", comment: "In Settings, Devices: the apps used most on a device. The placeholder is a list of app names."))
        // When it was used and for what first, which tell devices apart; the identifiers after.
        let use = LocalizedText.facts([days, used].compactMap { $0 })
        let facts = LocalizedText.facts([records, identifier, build].compactMap { $0 })
        var row = SettingsPage.Row(
            "devices.\(device.id)", kind, note: [use, facts].joined(separator: "\n"), keywords: [device.label ?? ""] + applications,
            control: .textField(value: device.label ?? "", placeholder: s(.init("Name", comment: "In Settings, Devices: what the field for the name the user gives a device shows while it has none."))) { text in
                do {
                    try await library.setLabel(text, forDevice: device.id)
                    return nil
                } catch {
                    let message = s(.init("The device name couldn’t be saved.", comment: "In Settings, Devices: an error under a name that couldn’t be saved. The typed name stays in the field."))
                    return LocalizedText.sentences([message, Self.deviceError(error, strings: s)])
                }
            }
        )
        // The whole identifier that the system's sync gives the device.
        row.toolTip = device.syncIdentifier
        return row
    }
}
