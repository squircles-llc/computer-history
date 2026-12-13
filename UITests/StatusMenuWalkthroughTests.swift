import XCTest

/// The Audio switch and its button in the menu AppKit tracks. The microphone is refused
/// so the button opens Audio in Settings, without showing any system request.
final class StatusMenuWalkthroughTests: Walkthrough {
    override var permissions: String? { "microphone=refused systemSound=allowed" }

    @MainActor private func openAudio() -> XCUIElement {
        statusItem.click()
        let row = app.switches["Audio"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 2))
        return row
    }

    @MainActor func testHoverAndClickOnTheButton() {
        let row = openAudio()
        let toggle = row.coordinate(withNormalizedOffset: CGVector(dx: 0.4, dy: 0.5))
        toggle.hover()
        capture("hover-audio-off")
        let off = row.value.map(String.init(describing:))
        XCTAssertNotNil(off)
        toggle.click()
        XCTAssertTrue(row.exists)
        XCTAssertNotEqual(row.value.map(String.init(describing:)), off)
        capture("hover-audio-on")
        toggle.click()
        XCTAssertEqual(row.value.map(String.init(describing:)), off)
        capture("hover-audio-off-again")
        toggle.click()
        let button = row.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 0.5)).withOffset(CGVector(dx: -60, dy: 0))
        button.hover()
        capture("hover-audio-button")
        button.click()
        XCTAssertTrue(app.windows["Audio"].firstMatch.waitForExistence(timeout: 2))
        capture("microphone-permission")
    }

    @MainActor func testKeyboardChoosesTheSwitchAndItsButtonSeparately() {
        let row = openAudio()
        row.hover()
        let off = row.value.map(String.init(describing:))
        XCTAssertNotNil(off)
        app.typeKey(.space, modifierFlags: [])
        XCTAssertTrue(row.exists)
        XCTAssertNotEqual(row.value.map(String.init(describing:)), off)
        app.typeKey(.tab, modifierFlags: [])
        capture("keyboard-audio-button")
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(app.windows["Audio"].firstMatch.waitForExistence(timeout: 2))
    }
}
