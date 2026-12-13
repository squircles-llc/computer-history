import AppKit
import Testing
@testable import App

/// The rows of the user's other devices in Settings, with what tells each from another and
/// the name the user gives it. Images go to the preview folder when one is given
/// (`TEST_RUNNER_PREVIEW_DIRECTORY`).
@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct DevicesSettingsTests {
    @Test func eachReportedDeviceIsListedAndCanBeNamed() async throws {
        let folder = TemporaryFolder.current.appending(path: "Devices-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: folder.appending(path: "Library")), commitInterval: .zero)
        let fixture = BiomeFixture(directory: folder.appending(path: "Biome"))
        let base = Date(timeIntervalSince1970: (Date().timeIntervalSince1970 - 86_400).rounded(.down))
        try fixture.writePeers([.init(identifier: "PHONE", platform: 2, build: "24C65"), .init(identifier: "TV", platform: 5, build: "23K54")])
        try fixture.write([
            BiomeFixture.appInFocus("com.example.maps", starting: true, at: base),
            BiomeFixture.appInFocus("com.example.mail", starting: true, at: base.addingTimeInterval(60)),
            BiomeFixture.appInFocus("com.example.maps", starting: true, at: base.addingTimeInterval(120)),
        ], to: .appInFocus, device: "PHONE")
        try fixture.write([BiomeFixture.appInFocus("com.example.films", starting: true, at: base.addingTimeInterval(30))], to: .appInFocus, device: "TV")
        let importer = BiomeImporter(
            library: library, recorder: ReadyImportLog(), store: fixture.store, isOn: { true }, cutoff: { nil }, now: { Date() }
        )
        _ = await importer.read()

        let services = await AppServices(
            preferences: Preferences(defaults: try #require(UserDefaults(suiteName: "DevicesSettingsTests-\(UUID().uuidString)"))),
            library: library, seeds: try await library.identifierSeeds(), system: .test()
        )
        let controller = SettingsWindowController(services: services, apps: AppCatalog())
        defer { controller.close() }
        await controller.indexed()
        controller.open(SettingsDestination(.otherDevices, subpage: .devices))
        let pane = try #require(controller.detailController as? SettingsPageViewController)
        await pane.loaded()
        #expect(pane.rowViews.map(\.row.title) == ["iPhone", "Apple TV"])
        // Under what the device is: first when it was used, then its records, the start of its identifier and its build.
        let lines = pane.rowViews.map { $0.noteText.components(separatedBy: "\n") }
        #expect(lines.map(\.count) == [2, 2])
        #expect(lines.map { $0.last?.components(separatedBy: " · ") } == [["3 records", "ID PHONE", "Build 24C65"], ["1 record", "ID TV", "Build 23K54"]])
        // An app is named only where its name is known: an identifier alone says nothing.
        #expect(pane.rowViews.allSatisfy { !$0.noteText.contains("Most used") && !$0.noteText.contains("com.example") })
        // The name the user gives is a value at the trailing edge, with a placeholder while there is none.
        #expect(pane.rowViews.allSatisfy { $0.field?.stringValue == "" && $0.field?.placeholderString == "Name" && $0.field?.isBordered == false })
        #expect(pane.rowViews.map(\.row.toolTip) == ["PHONE", "TV"])

        // A name typed into a device's field is stored, and the rows are read again.
        let phone = try #require(try await library.devices().first { $0.syncIdentifier == "PHONE" })
        let row = try #require(pane.rowViews.first)
        let field = try #require(row.field)
        try await library.commit()
        let database = try SQLiteDatabase.beside(library)
        try database.execute("CREATE TRIGGER stop BEFORE UPDATE OF label ON device BEGIN SELECT RAISE(ABORT, 'stopped'); END")
        field.stringValue = " Work Phone "
        let end = Notification(name: NSControl.textDidEndEditingNotification, object: field)
        row.controlTextDidEndEditing(end)
        await row.saving?.value
        #expect(field.stringValue == " Work Phone " && row.noteText.contains("The device name couldn’t be saved."))
        #expect(try await library.devices().first { $0.id == phone.id }?.label == nil)
        #expect(!controller.sidebar.index.results(for: "Work Phone").contains { $0.destination.row == row.row.id })

        try await library.commit()
        try database.execute("DROP TRIGGER stop; ALTER TABLE importOrigin RENAME TO unavailableOrigin")
        NotificationCenter.default.post(name: .libraryDidDeleteRecordings, object: library)
        await pane.loaded()
        let retry = try #require(pane.rowView("devices.error")?.button)
        try database.execute("ALTER TABLE unavailableOrigin RENAME TO importOrigin")
        retry.performClick(nil)
        await pane.loaded()
        #expect(pane.rowView(row.row.id)?.field?.stringValue == " Work Phone ")
        #expect(pane.rowView(row.row.id)?.noteText.contains("couldn’t be saved") == true)
        row.controlTextDidEndEditing(end)
        await row.saving?.value
        await pane.loaded()
        await controller.indexed()
        #expect(try await library.devices().first { $0.id == phone.id }?.label == "Work Phone")
        #expect(pane.rowViews.first?.field?.stringValue == "Work Phone")
        #expect(controller.sidebar.index.results(for: "Work Phone").contains { $0.destination.row == row.row.id })

        for (appearanceName, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            try PreviewImage.write(pane.view, appearance: appearance, name: "settings-devices-\(appearanceName)")
        }
        let deletion = await services.deleteAllRecordings()
        try deletion.requireComplete()
        await pane.loaded()
        await controller.indexed()
        #expect(pane.rowView(row.row.id) == nil)
        #expect(!controller.sidebar.index.results(for: "Work Phone").contains { $0.destination.row == row.row.id })
        await services.activity.shutDown()
        await services.capture.shutDown()
        await services.audio.stop()
        await #expect(throws: Library.DeviceNotFound.self) { try await library.setLabel("Gone", forDevice: -1) }
    }

    @Test func aReadFailureCanBeRetriedAndOnlyARefusalExplainsAnEmptyListByAccess() async throws {
        let directory = TemporaryFolder.current.appending(path: "Devices-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory), commitInterval: .zero)
        let decisions = TestPermissions()
        var system = SystemSources.test()
        system.permissions.state = { decisions[$0] }
        let services = await AppServices(
            preferences: Preferences(defaults: try #require(UserDefaults(suiteName: "DevicesSettingsTests-\(UUID().uuidString)"))),
            library: library, seeds: try await library.identifierSeeds(), system: system
        )
        let database = try SQLiteDatabase.beside(library)
        try database.execute("ALTER TABLE importOrigin RENAME TO unavailableOrigin")
        let (pane, window) = try settingsSubpage(.devices, services: services)
        defer { window.close() }
        await pane.loaded()
        let failed = try #require(pane.rowView("devices.error"))
        #expect(failed.titleText == "The devices couldn’t be loaded." && !failed.noteText.isEmpty)
        let retry = try #require(failed.button)
        #expect(retry.title == "Try Again")
        try database.execute("ALTER TABLE unavailableOrigin RENAME TO importOrigin")
        retry.performClick(nil)
        await pane.loaded()
        #expect(pane.rowView("devices.list.empty")?.titleText == "No other device’s activity has been reported.")
        decisions[.fullDiskAccess] = .notDecided
        await services.permissions.check().value
        await pane.loaded()
        #expect(pane.rowView("devices.list.empty")?.titleText == "No other device’s activity has been reported.")
        decisions[.fullDiskAccess] = .refused
        await services.permissions.check().value
        await pane.loaded()
        #expect(pane.rowView("devices.list.empty")?.titleText.contains(Permission.fullDiskAccess.settingsPlace) == true)
    }

    /// The device used most recently is first, by the day of its latest record and no
    /// closer; on one day, the one with the most records; then the one the library knew first.
    @Test func theDevicesAreInTheOrderOfTheirLastDayThenTheirRecords() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        func moment(_ day: Int, _ hour: Int) throws -> Date { try #require(calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour))) }
        func device(_ id: Int64, last: Date, records: Int) -> ReportedDevice {
            ReportedDevice(device: DeviceRecord(id: id), interval: DateInterval(start: last.addingTimeInterval(-86_400), end: last), recordCount: records, applications: [])
        }
        let devices = [
            device(1, last: try moment(10, 23), records: 900),
            // The same day as the next two: the hour does not count, the records do.
            device(2, last: try moment(11, 1), records: 50),
            device(3, last: try moment(11, 22), records: 20),
            device(4, last: try moment(11, 9), records: 50),
            device(5, last: try moment(9, 12), records: 5_000),
        ]
        #expect(SettingsCatalog.ordered(devices, calendar: calendar).map(\.device.id) == [2, 4, 3, 1, 5])
        #expect(SettingsCatalog.ordered(devices.reversed(), calendar: calendar).map(\.device.id) == [2, 4, 3, 1, 5])
        // The day is the user's: an hour after midnight elsewhere is still the day before here.
        var eastern = calendar
        eastern.timeZone = try #require(TimeZone(identifier: "Asia/Tokyo"))
        #expect(SettingsCatalog.ordered(devices, calendar: eastern).map(\.device.id) != [2, 4, 3, 1, 5])
    }
}
