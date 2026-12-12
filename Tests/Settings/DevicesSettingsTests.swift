import AppKit
import Testing
@testable import App

/// The rows of the user's other devices in Settings, with what tells each from another and
/// the name the user gives it. Images go to the preview folder when one is given
/// (`TEST_RUNNER_PREVIEW_DIRECTORY`).
@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct DevicesSettingsTests {
    @Test func eachReportedDeviceIsListedAndCanBeNamed() async throws {
        let folder = TemporaryFolder.current.appending(path: "Devices-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: folder.appending(path: "Library")))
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
            library: library, store: fixture.store, isOn: { true }, excludedBundleIDs: { [] }, cutoff: { nil }, now: { Date() }
        )
        _ = await importer.read()

        let services = AppServices(
            preferences: Preferences(defaults: try #require(UserDefaults(suiteName: "DevicesSettingsTests-\(UUID().uuidString)"))),
            library: library, seeds: try await library.identifierSeeds(), system: .test()
        )
        let (pane, window) = settingsPane(.devices, services: services)
        defer { window.close() }
        await pane.loaded()
        #expect(pane.rowViews.map(\.row.title) == ["iPhone", "Apple TV"])
        #expect(pane.rowViews.map { $0.noteText.components(separatedBy: " · ").first } == ["Build 24C65", "Build 23K54"])
        #expect(pane.rowViews.map { $0.noteText.components(separatedBy: "\n").last } == ["Most used: com.example.maps, com.example.mail", "Most used: com.example.films"])
        #expect(pane.rowViews.allSatisfy { $0.field?.stringValue == "" && $0.field?.placeholderString == $0.row.title })

        // A name typed into a device's field is stored, and the rows are read again.
        let phone = try #require(try await library.devices().first { $0.syncIdentifier == "PHONE" })
        let field = try #require(pane.rowViews.first?.field)
        field.stringValue = " Work Phone "
        pane.rowViews.first?.controlTextDidEndEditing(Notification(name: NSControl.textDidEndEditingNotification, object: field))
        while try await library.devices().first(where: { $0.id == phone.id })?.label != "Work Phone" { await Task.yield() }
        while pane.rowViews.first?.field?.stringValue != "Work Phone" { await Task.yield() }

        for (appearanceName, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            try PreviewImage.write(pane.view, appearance: appearance, name: "settings-devices-\(appearanceName)")
        }
    }
}
