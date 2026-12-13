import AppKit
import Testing
@testable import App

/// The pop-up button of Settings, measured against a grouped form's: its size, where its
/// value and chip stand in the row, and the bezel under the pointer.
@MainActor @Suite(.temporaryFolder, .timeLimit(.minutes(1))) struct SettingsPopUpButtonTests {
    @Test func itIsAsWideAsItsWidestChoiceAndStandsOnTheRowsEdges() async throws {
        let directory = TemporaryFolder.current.appending(path: "SettingsPopUpButtonTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "SettingsPopUpButtonTests-\(UUID().uuidString)")))
        let services = await AppServices(preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: .test())
        let (pane, window) = settingsPane(.general, services: services)
        defer { window.close() }
        pane.view.layoutSubtreeIfNeeded()
        let row = try #require(pane.rowView("general.storage.retention"))
        let popUp = try #require(row.popUp as? SettingsPopUpButton)
        // As wide as the widest choice with the space before it, the gap, the chip and the
        // space after it; as high as a grouped form's.
        let widest = popUp.itemTitles.map { ($0 as NSString).size(withAttributes: [.font: popUp.font!]).width }.max() ?? 0
        #expect(popUp.frame.height == SettingsPopUpButton.height)
        #expect(abs(popUp.frame.width - (12 + widest + 6 + 20 + 3.5)) <= 1.5)
        // The chip ends at the row's content edge; the bezel reaches past it.
        let frame = row.convert(popUp.frame, from: popUp.superview)
        #expect(abs(frame.maxX - SettingsPopUpButton.trailing - (row.bounds.maxX - SettingsRowView.inset)) <= 0.5)
        // The value sits on the title's baseline.
        let title = row.titleFrame
        let titleBaseline = row.isFlipped ? title.minY + NSFont.systemFont(ofSize: NSFont.systemFontSize).ascender : title.maxY - NSFont.systemFont(ofSize: NSFont.systemFontSize).ascender
        let valueBaseline = row.isFlipped ? frame.minY + popUp.firstBaselineOffsetFromTop : frame.maxY - popUp.firstBaselineOffsetFromTop
        #expect(abs(titleBaseline - valueBaseline) <= 1)
        // The pointer is followed from the start, in any window.
        #expect(popUp.trackingAreas.contains { $0.owner === popUp && $0.options.contains(.activeAlways) && $0.options.contains(.mouseEnteredAndExited) })
        // Keyboard and VoiceOver are the pop-up button's own.
        #expect([popUp.accessibilityRole(), popUp.cell?.accessibilityRole()].contains(.popUpButton) && popUp.accessibilityLabel() == row.row.title)
    }
}
