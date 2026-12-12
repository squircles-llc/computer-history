import AppKit
import Testing
@testable import App

/// The shortcut that toggles the overlay, pressed again while the overlay is still being
/// prepared, asks for it to be closed: it is not shown.
@MainActor @Suite(.temporaryFolder) struct TimelineWindowControllerTests {
    @Test(.timeLimit(.minutes(1))) func aSecondPressWhileOpeningKeepsTheOverlayClosed() async throws {
        let directory = TemporaryFolder.current.appending(path: "TimelineWindowControllerTests-\(UUID().uuidString)")
        let library = try Library(location: LibraryLocation(directory: directory))
        let preferences = Preferences(defaults: try #require(UserDefaults(suiteName: "TimelineWindowControllerTests-\(UUID().uuidString)")))
        let services = await AppServices(
            preferences: preferences, library: library, seeds: try await library.identifierSeeds(), system: .test(clock: TestClock())
        )
        var orderedIn: [NSWindow] = []
        let foreground = Foreground(system: Foreground.System(
            requestActivation: {}, makeFrontmost: { true }, frontmostApplication: { nil }, isActive: { true }, keyWindow: { nil },
            activationPolicy: { .accessory }, setActivationPolicy: { _ in }, pointerScreen: { nil }, orderIn: { orderedIn.append($0) }, orderInWithoutFocus: { _ in },
            runModal: { _ in .abort }, abortModal: { _ in }, beginSavePanel: { _, _ in }, activate: { _ in }
        ), notificationCenter: NotificationCenter())
        let controller = TimelineWindowController(services: services, foreground: foreground)

        controller.toggle()
        controller.toggle()
        await controller.opening?.value
        #expect(orderedIn.isEmpty)
        #expect(!controller.isVisible)

        // Pressed three times, the last press asks for it open.
        controller.toggle()
        controller.toggle()
        controller.toggle()
        await controller.opening?.value
        #expect(orderedIn.count == 1)
    }
}
