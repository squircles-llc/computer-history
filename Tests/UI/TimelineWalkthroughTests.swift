import XCTest

final class TimelineWalkthroughTests: Walkthrough {
    override var permissions: String? { "microphone=refused systemSound=allowed" }

    @MainActor func testStatusMenu() {
        pause(2)
        statusItem.click()
        pause(0.5)
        capture("menu")
        app.typeKey(.escape, modifierFlags: [])
    }

    @MainActor func testScrubbingAndSearch() {
        openTimeline()
        capture("timeline-now")

        let size = screenSize
        let center = screenPoint(x: size.width / 2, y: size.height / 2)
        center.scroll(byDeltaX: 0, deltaY: 400)
        pause(1.5)
        capture("timeline-scrubbed")

        app.typeKey(.leftArrow, modifierFlags: [])
        pause(1)
        capture("timeline-stepped")

        app.typeKey("f", modifierFlags: .command)
        app.typeText("search")
        pause(2.5)
        capture("search-results")

        closeWithEscape()
    }

    @MainActor private func closeWithEscape() {
        let more = app.buttons["More"].firstMatch
        XCTAssertTrue(more.exists)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(more.waitForNonExistence(timeout: 3))
    }

    /// A pause of a few seconds is joined to the frames around it, with a label on the picture.
    @MainActor func testShortPauseIsLabelled() {
        pause(4)
        // The header's switch leaves the menu open; Escape closes it.
        statusItem.click()
        capture("status-menu")
        app.switches["Computer History"].firstMatch.click()
        capture("status-menu-not-recording")
        app.typeKey(.escape, modifierFlags: [])
        pause(4)
        statusItem.click()
        app.switches["Computer History"].firstMatch.click()
        app.typeKey(.escape, modifierFlags: [])
        pause(3)
        openTimeline()
        // Each press goes back 3 seconds at the default zoom: into the pause.
        app.typeKey(.leftArrow, modifierFlags: [])
        app.typeKey(.leftArrow, modifierFlags: [])
        pause(1)
        capture("short-pause-labelled")
        app.typeKey(.escape, modifierFlags: [])
    }

    @MainActor func testCollapsingSearchKeepsTheOverlayOpen() {
        pause(3)
        openTimeline()
        app.buttons["Collapse"].firstMatch.click()
        pause(0.12)
        capture("search-collapsing")
        pause(0.8)
        capture("search-collapsed")
        // The overlay is still there: its controls exist and the search pill has appeared.
        XCTAssertTrue(app.buttons["More"].firstMatch.exists)
        XCTAssertTrue(app.buttons["Search"].firstMatch.exists)

        app.buttons["Search"].firstMatch.click()
        pause(0.12)
        capture("search-expanding")
        pause(0.8)
        capture("search-expanded")
        XCTAssertTrue(app.buttons["Collapse"].firstMatch.exists)
        app.buttons["Collapse"].firstMatch.click()
        XCTAssertTrue(app.buttons["Search"].firstMatch.waitForExistence(timeout: 3))
        closeWithEscape()
        openTimeline()
        XCTAssertTrue(app.buttons["Search"].firstMatch.waitForExistence(timeout: 3))
        let size = screenSize
        screenPoint(x: size.width / 2, y: size.height / 2).click()
        closeWithEscape()
    }

    /// The panel and its glass resize as one, and the list of apps stays on its button,
    /// while a change of filter resizes the panel: one picture in the middle of the change
    /// and one after it, each way.
    @MainActor func testTheSearchPanelResizesWithTheAppList() {
        pause(3)
        openTimeline()
        app.buttons["Apps"].firstMatch.click()
        pause(0.5)
        app.checkBoxes["Marked"].firstMatch.click()
        pause(0.1)
        capture("search-growing-with-app-list")
        pause(0.8)
        capture("search-grown-with-app-list")
        app.checkBoxes["Marked"].firstMatch.click()
        pause(0.1)
        capture("search-shrinking-with-app-list")
        pause(0.8)
        capture("search-shrunk-with-app-list")
    }

    @MainActor func testMarkedWithNoRecording() {
        openTimeline()
        app.buttons["More"].firstMatch.click()
        let marker = app.menuItems["Add Marker"].firstMatch
        XCTAssertTrue(marker.isEnabled, "Adding a marker is available at Now")
        marker.click()
        pause(0.4)
        capture("marker-toast-now")

        // A fresh Debug library has no frame at the marker. The controller test
        // supplies a frame and checks Escape with a result selected.
        app.checkBoxes["Marked"].firstMatch.click()
        let empty = app.staticTexts.matching(NSPredicate(format: "value == 'Filtered by Marked'")).firstMatch
        XCTAssertTrue(empty.waitForExistence(timeout: 3))
        capture("marked-without-recording")
        closeWithEscape()
    }

    @MainActor func testClickingTheTimelineBarJumpsThere() {
        pause(3)
        openTimeline()
        let size = screenSize
        // A point on the bar well left of the playhead, in the past.
        screenPoint(x: size.width * 0.3, y: size.height - 38).click()
        pause(1.5)
        capture("bar-clicked")
        XCTAssertTrue(app.buttons["Return to Now"].firstMatch.exists, "Clicking the bar should leave Now")
    }

    @MainActor func testOptionScrollAndKeysZoomTheTimeline() {
        pause(3)
        openTimeline()
        app.buttons["Zoom"].firstMatch.click()
        let slider = app.sliders["Zoom Level"].firstMatch
        XCTAssertTrue(slider.waitForExistence(timeout: 3))
        func zoomLevel() -> Double { (slider.value as? Double) ?? Double("\(slider.value ?? "")") ?? .nan }
        let initial = zoomLevel()

        let size = screenSize
        XCUIElement.perform(withKeyModifiers: .option) {
            screenPoint(x: size.width * 0.3, y: size.height - 38).scroll(byDeltaX: 0, deltaY: -100)
        }
        pause(0.5)
        let afterScroll = zoomLevel()
        XCTAssertNotEqual(afterScroll, initial, "Option-scroll should change the zoom")

        app.typeKey("-", modifierFlags: .command)
        pause(0.3)
        XCTAssertLessThan(zoomLevel(), afterScroll, "Command-minus should zoom out")
        app.typeKey("=", modifierFlags: .command)
        pause(0.3)
        XCTAssertEqual(zoomLevel(), afterScroll, accuracy: 0.01, "Command-plus should undo Command-minus")
        capture("zoomed")
        closeWithEscape()
    }

    @MainActor func testTimelineControls() {
        pause(3)
        openTimeline()
        let size = screenSize
        screenPoint(x: size.width / 2, y: size.height / 2).scroll(byDeltaX: 0, deltaY: 600)
        pause(1.5)

        app.buttons["Zoom"].firstMatch.click()
        pause(0.5)
        capture("zoom-slider")

        // Highlighting needs the frame's text analysis, which follows the frame by a moment.
        app.checkBoxes["Highlight Text"].firstMatch.click()
        // Until the text can be selected, the toggle shows its progress indicator.
        capture("text-loading")
        pause(2)
        capture("text-highlighted")
        app.checkBoxes["Highlight Text"].firstMatch.click()

        app.buttons["More"].firstMatch.click()
        pause(0.5)
        capture("more-menu")
        app.typeKey(.escape, modifierFlags: [])
        pause(0.3)

        // The time pill is the button whose title ends in "ago".
        app.buttons.matching(NSPredicate(format: "title ENDSWITH 'ago' OR title BEGINSWITH 'Today'")).firstMatch.click()
        pause(0.8)
        capture("date-picker")

        // Choosing the earliest hour that has recordings moves the timeline there.
        let timePill = app.buttons.matching(NSPredicate(format: "title ENDSWITH 'ago' OR title BEGINSWITH 'Today'")).firstMatch
        let before = timePill.title
        let hours = app.buttons.matching(NSPredicate(format: "(title ENDSWITH 'AM' OR title ENDSWITH 'PM') AND enabled == true"))
        XCTAssertGreaterThan(hours.count, 0, "Some hour of today has recordings")
        hours.firstMatch.click()
        pause(1.5)
        capture("date-picker-hour-chosen")
        XCTAssertNotEqual(timePill.title, before, "Choosing an hour should move the timeline")
    }
}

final class MomentInfoWalkthroughTests: Walkthrough {
    /// A text in full, at rest and with the pointer over its back button, light and dark.
    @MainActor func testTextInFull() {
        for dark in [false, true] {
            relaunch(dark: dark)
            let appearance = dark ? "dark" : "light"
            pause(6) // Let a few frames, and the text of their windows, be recorded.
            openTimeline()
            // The info is off at Now; one frame back has some.
            app.typeKey(.leftArrow, modifierFlags: [])
            pause(0.5)
            app.buttons["Get Info"].firstMatch.click()
            pause(1)
            let showAll = app.buttons["Show All"].firstMatch
            if !showAll.exists {
                // The group of texts was left closed.
                app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Text'")).firstMatch.click()
                pause(0.5)
            }
            capture("info-\(appearance)")
            XCTAssertTrue(showAll.waitForExistence(timeout: 2), "Some text of the moment can be shown in full")
            showAll.click()
            // Away from the back button, for the page at rest.
            screenPoint(x: 40, y: screenSize.height / 2).hover()
            pause(0.8)
            capture("page-\(appearance)-rest")
            app.buttons["Back"].firstMatch.hover()
            pause(0.8)
            capture("page-\(appearance)-hover")
            app.buttons["Back"].firstMatch.click()
            pause(0.5)
            capture("info-\(appearance)-back")
            app.typeKey(.escape, modifierFlags: [])
            pause(0.3)
            app.typeKey(.escape, modifierFlags: [])
        }
    }
}

final class SearchWalkthroughTests: Walkthrough {
    override var permissions: String? { "microphone=refused systemSound=allowed" }
    override var includesMarkedFrame: Bool { true }

    @MainActor func testTheaterModeKeepsTheRecordingOpen() {
        continueAfterFailure = false
        openTimeline()
        app.checkBoxes["Marked"].firstMatch.click()
        let grid = app.descendants(matching: .any)["search.results"].firstMatch
        XCTAssertTrue(grid.waitForExistence(timeout: 5))
        grid.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 110, dy: 80)).click()
        let now = app.buttons["Return to Now"].firstMatch
        XCTAssertTrue(now.waitForExistence(timeout: 3))
        let more = app.buttons["More"].firstMatch
        let theater = app.menuItems["Theater Mode"].firstMatch
        more.click()
        XCTAssertTrue(theater.waitForExistence(timeout: 3))
        theater.click()
        XCTAssertTrue(theater.waitForNonExistence(timeout: 3))
        pause(0.9)
        app.typeKey("t", modifierFlags: [.control, .option])
        pause(0.9)
        capture("theater-shortcut-off")
        XCTAssertTrue(now.exists)
        app.typeKey("t", modifierFlags: [.control, .option])
        pause(0.9)
        capture("theater-shortcut-on")
        // A click below the picture must not select text or take Escape away.
        screenPoint(x: screenSize.width * 0.35, y: screenSize.height * 0.84).click()
        XCTAssertTrue(now.exists)
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(more.waitForNonExistence(timeout: 3))
    }

    @MainActor func testClickingAndDraggingAMarkedResult() {
        continueAfterFailure = false
        openTimeline()
        app.checkBoxes["Marked"].firstMatch.click()
        let grid = app.descendants(matching: .any)["search.results"].firstMatch
        XCTAssertTrue(grid.waitForExistence(timeout: 5))
        // The library contains just one result, at the top left. Click its picture
        // directly, without first giving the grid focus.
        let picture = grid.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 110, dy: 80))
        picture.click()
        let search = app.buttons["Search"].firstMatch
        let now = app.buttons["Return to Now"].firstMatch
        XCTAssertTrue(search.waitForExistence(timeout: 3))
        XCTAssertTrue(now.waitForExistence(timeout: 3))
        capture("result-opened")

        search.click()
        XCTAssertTrue(grid.waitForExistence(timeout: 3))
        // Release on empty space in the same grid. The result should be selected,
        // with the keyboard still in the grid, so Return can open it.
        let empty = grid.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.5))
        picture.click(forDuration: 0.1, thenDragTo: empty)
        XCTAssertFalse(grid.waitForNonExistence(timeout: 0.5))
        XCTAssertFalse(search.exists)
        capture("result-after-drag")
        app.typeKey(.return, modifierFlags: [])
        XCTAssertTrue(search.waitForExistence(timeout: 3))
        XCTAssertTrue(grid.waitForNonExistence(timeout: 3))
        app.typeKey(.escape, modifierFlags: [])
        XCTAssertTrue(app.buttons["More"].firstMatch.waitForNonExistence(timeout: 3))
    }
}

final class SettingsWalkthroughTests: Walkthrough {
    override var permissions: String? { "microphone=refused systemSound=refused" }

    @MainActor func testEveryPane() {
        continueAfterFailure = false
        XCTAssertTrue(statusItem.waitForExistence(timeout: 5))
        statusItem.click()
        // The main menu has a Settings item too; this is the one in the status menu.
        statusItem.menuItems["Settings…"].firstMatch.click()
        let window = app.windows.firstMatch
        let sidebar = window.tables["Settings"]
        XCTAssertTrue(sidebar.waitForExistence(timeout: 3))
        for pane in [
            "General", "Search", "Shortcuts", "Screen", "Window Text", "Audio",
            "Keyboard & Clicks", "Clipboard", "Now Playing", "Other Devices", "About"
        ] {
            sidebar.staticTexts[pane].firstMatch.click()
            XCTAssertTrue(app.windows[pane].firstMatch.waitForExistence(timeout: 3))
            capture("settings-" + pane.lowercased())
        }
        // A search with a typing mistake, its first result opened from the keyboard, and Back.
        let field = window.searchFields.firstMatch
        field.click()
        field.typeText("retntion")
        pause(0.5)
        capture("settings-search")
        field.typeText("\r")
        pause(1)
        capture("settings-search-result")
        window.toolbars.buttons["Back"].firstMatch.click()
        pause(0.8)
        capture("settings-back")
    }
}
