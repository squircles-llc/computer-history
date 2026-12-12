import AppKit
import Testing
@testable import App

/// The list of the user's other devices in Settings, with what tells each from another and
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
        let pane = DevicesSettingsViewController(services: services, title: "Devices", symbolName: "laptopcomputer.and.iphone")
        let window = NSWindow(contentViewController: pane)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        await pane.reload()
        #expect(pane.rows.map { $0[1] } == ["iPhone\nBuild 24C65", "Apple TV\nBuild 23K54"])
        #expect(pane.rows.map { $0[3] } == ["com.example.maps\ncom.example.mail", "com.example.films"])
        #expect(pane.rows.allSatisfy { $0[0].isEmpty })

        let phone = try #require(try await library.devices().first { $0.syncIdentifier == "PHONE" })
        try await library.setLabel("Work Phone", forDevice: phone.id)
        await pane.reload()
        #expect(pane.rows.first?[0] == "Work Phone")

        window.setContentSize(pane.view.fittingSize)
        for (appearanceName, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
            try PreviewImage.write(pane.view, appearance: appearance, name: "settings-devices-\(appearanceName)")
        }
    }
}
