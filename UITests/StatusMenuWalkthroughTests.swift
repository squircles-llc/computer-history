import XCTest

extension Walkthrough {
    /// The menu rechecks permissions before changing the shared setting.
    @MainActor fileprivate func checkAudio(_ control: XCUIElement, isOn: Bool, file: StaticString = #filePath, line: UInt = #line) {
        let expected = isOn ? "1" : "0"
        let matches = NSPredicate(format: "value == %@ OR value == %@", NSNumber(value: isOn), expected)
        let change = XCTNSPredicateExpectation(predicate: matches, object: control)
        XCTAssertEqual(XCTWaiter.wait(for: [change], timeout: 3), .completed, file: file, line: line)
    }
}

/// The Audio switch and its button in the menu AppKit tracks. The microphone is refused
/// so the button opens Audio in Settings, without showing any system request.
final class StatusMenuWalkthroughTests: Walkthrough {
    override var permissions: String? { "microphone=refused systemSound=allowed" }

    @MainActor private func openAudio() -> XCUIElement {
        XCTAssertTrue(statusItem.waitForExistence(timeout: 5))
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
        checkAudio(row, isOn: false)
        toggle.click()
        XCTAssertTrue(row.exists)
        checkAudio(row, isOn: true)
        capture("hover-audio-on")
        toggle.click()
        checkAudio(row, isOn: false)
        capture("hover-audio-off-again")
        toggle.click()
        checkAudio(row, isOn: true)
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
        checkAudio(row, isOn: false)
        app.typeKey(.space, modifierFlags: [])
        XCTAssertTrue(row.exists)
        checkAudio(row, isOn: true)
        app.typeKey(.tab, modifierFlags: [])
        capture("keyboard-audio-button")
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(app.windows["Audio"].firstMatch.waitForExistence(timeout: 2))
    }
}

/// With no input allowed, the menu points at both permissions. The switch in
/// Settings can still turn Audio off without asking for either permission.
final class AudioPermissionWalkthroughTests: Walkthrough {
    override var permissions: String? { "microphone=refused systemSound=refused" }

    @MainActor func testTurningOffAudioWithNeitherPermission() {
        continueAfterFailure = false
        XCTAssertTrue(statusItem.waitForExistence(timeout: 5))
        statusItem.click()
        let row = app.switches["Audio"].firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 3))
        checkAudio(row, isOn: false)
        row.click()
        checkAudio(row, isOn: true)
        capture("audio-needs-permission")
        row.click()
        let pane = app.windows["Audio"].firstMatch
        XCTAssertTrue(pane.waitForExistence(timeout: 3))
        for id in ["audio.permissions.microphone", "audio.permissions.systemSound"] {
            XCTAssertTrue(pane.buttons[id].firstMatch.waitForExistence(timeout: 3))
        }
        capture("audio-both-permissions")
        let toggle = pane.switches["audio.recording"].firstMatch
        XCTAssertTrue(toggle.exists)
        checkAudio(toggle, isOn: true)
        toggle.click()
        checkAudio(toggle, isOn: false)
        statusItem.click()
        XCTAssertTrue(row.waitForExistence(timeout: 3))
        checkAudio(row, isOn: false)
        app.typeKey(.escape, modifierFlags: [])
    }
}
