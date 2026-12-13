import AppKit
import Testing
@testable import App

/// The date and hour picker: the hours are the selected day's own, on days the clocks change
/// too; every day and hour can be reached from the keyboard and is read out in full; and the
/// text fits in the user's language.
@MainActor @Suite(.temporaryFolder) struct DateJumpViewControllerTests {
    private static let zone = TimeZone(identifier: "America/Los_Angeles")!

    private static func calendar(_ locale: String) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        calendar.locale = Locale(identifier: locale)
        return calendar
    }

    private static func date(_ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar("en_US").date(from: DateComponents(year: 2026, month: month, day: day, hour: hour, minute: minute))!
    }

    /// A library with a frame at each of `dates`.
    private func makeLibrary(frames dates: [Date]) async throws -> Library {
        let library = try Library(location: LibraryLocation(directory: TemporaryFolder.current.appending(path: "Library-\(UUID().uuidString)")))
        let start = try #require(dates.min())
        try await library.insert(ChunkRecord(id: 1, relativePath: "1.mov", displayID: 1, width: 10, height: 10, startDate: start))
        for (index, date) in dates.sorted().enumerated() {
            try await library.insert(FrameRecord(id: Int64(index + 1), date: date, chunkID: 1, chunkIndex: index, windowSpanID: nil))
        }
        try await library.sealChunk(id: 1, frameCount: dates.count, byteCount: 30)
        return library
    }

    @MainActor private struct Picker {
        let controller: DateJumpViewController
        let window: NSWindow
        var jumps: [Date] { box.jumps }
        let box: Box

        final class Box { var jumps: [Date] = [] }

        var hourButtons: [NSButton] {
            let list = descendants(of: controller.view).compactMap { $0 as? NSScrollView }.first?.documentView
            return (list?.subviews.compactMap { $0 as? NSButton } ?? []).sorted { $0.frame.minY < $1.frame.minY }
        }

        /// The days of the month on display, in order.
        var dayButtons: [NSButton] {
            let list = descendants(of: controller.view).compactMap { $0 as? NSScrollView }.first?.documentView
            return descendants(of: controller.view)
                .compactMap { $0 as? NSButton }
                .filter { $0.superview !== list && $0.image == nil && !$0.isHidden }
                .sorted { $0.tag < $1.tag }
        }

        func descendants(of view: NSView) -> [NSView] { view.subviews.flatMap { [$0] + descendants(of: $0) } }
    }

    private func makePicker(library: Library, date: Date, now: Date, locale: String = "en_US") -> Picker {
        let controller = DateJumpViewController(library: library, date: date, now: now, calendar: Self.calendar(locale))
        let box = Picker.Box()
        controller.onJump = { box.jumps.append($0) }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 10, height: 10), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = controller.view
        controller.viewWillAppear()
        return Picker(controller: controller, window: window, box: box)
    }

    /// Waits for the picker to read which hours have recordings; the test's time limit ends a
    /// wait for one that never comes.
    private func waitForRecordings(_ picker: Picker) async throws {
        while !picker.hourButtons.contains(where: \.isEnabled) { try await Task.sleep(for: .milliseconds(10)) }
    }

    /// On the day the clocks go forward the day has 23 hours, and on the day they go back 25;
    /// each hour button is labelled by its own start and goes to it.
    @Test(.timeLimit(.minutes(1)), arguments: [(3, 8, 23), (11, 1, 25)])
    func theHoursAreTheSelectedDaysOwn(month: Int, day: Int, count: Int) async throws {
        let library = try await makeLibrary(frames: [Self.date(month, day, 9, 30)])
        let picker = makePicker(library: library, date: Self.date(month, day, 9, 30), now: Self.date(12, 1, 12))
        let buttons = picker.hourButtons
        #expect(buttons.count == count)
        var calendar = Self.calendar("en_US")
        calendar.timeZone = Self.zone
        let dayStart = calendar.startOfDay(for: Self.date(month, day, 12))
        let starts = (0..<count).map { dayStart.addingTimeInterval(Double($0) * 3600) }
        let format = Date.FormatStyle(locale: calendar.locale!, calendar: calendar, timeZone: Self.zone).hour()
        // The hour the day has twice says its time zone; every other hour is the hour alone.
        let titles = starts.map { $0.formatted(format) }
        let expected = starts.map { start in
            titles.filter { $0 == start.formatted(format) }.count > 1 ? start.formatted(format.timeZone(.specificName(.short))) : start.formatted(format)
        }
        #expect(buttons.map(\.title) == expected)
        #expect(Set(buttons.map(\.title)).count == count)
        if count == 25 { #expect(buttons[1].title.hasSuffix("PDT") && buttons[2].title.hasSuffix("PST") && buttons[3].title.hasSuffix("AM")) }
        for button in buttons { button.sendAction(button.action, to: button.target) }
        #expect(picker.jumps == starts)
        // The hour that holds the frame is the selected one and can be chosen.
        try await waitForRecordings(picker)
        let nineThirty = try #require(starts.firstIndex { $0 > Self.date(month, day, 9, 30) }) - 1
        #expect(buttons.indices.filter { buttons[$0].isEnabled } == [nineThirty])
    }

    /// A day on which the clocks change, chosen from another day, keeps the hour of the clock.
    @Test(.timeLimit(.minutes(1))) func aDayChosenKeepsTheHourOfTheClock() async throws {
        let library = try await makeLibrary(frames: [Self.date(3, 7, 16, 10), Self.date(3, 8, 16, 40)])
        let picker = makePicker(library: library, date: Self.date(3, 7, 16, 10), now: Self.date(3, 20, 12))
        try await waitForRecordings(picker)
        let eighth = try #require(picker.dayButtons.first { $0.title == "8" })
        eighth.sendAction(eighth.action, to: eighth.target)
        #expect(picker.jumps == [Self.date(3, 8, 16)])
        #expect(picker.hourButtons.count == 23)
    }

    @Test(.timeLimit(.minutes(1))) func aMarkerAtThePresentCountsButLaterRecordingsDoNot() async throws {
        let now = Self.date(12, 3, 14)
        let library = try await makeLibrary(frames: [Self.date(12, 3, 9, 30), Self.date(12, 3, 15, 30)])
        try await library.addMarker(at: now)
        let picker = makePicker(library: library, date: now, now: now)
        try await waitForRecordings(picker)
        let hours = picker.hourButtons
        #expect(hours.indices.filter { hours[$0].isEnabled } == [9, 14])
        let markerHour = try #require(hours.last { $0.isEnabled })
        markerHour.sendAction(markerHour.action, to: markerHour.target)
        #expect(picker.jumps == [now])
    }

    /// Every day, hour and chevron takes the keyboard's focus; a day is read out as its full
    /// date; the arrow keys move between the days and hours that can be chosen, and Return
    /// chooses the one in focus.
    @Test(.timeLimit(.minutes(1))) func everyDayAndHourCanBeReachedFromTheKeyboard() async throws {
        let library = try await makeLibrary(frames: [Self.date(12, 1, 9, 30), Self.date(12, 3, 9, 30), Self.date(12, 3, 14, 30)])
        let picker = makePicker(library: library, date: Self.date(12, 3, 9, 30), now: Self.date(12, 11, 12))
        try await waitForRecordings(picker)
        let buttons = picker.descendants(of: picker.controller.view).compactMap { $0 as? NSButton }
        #expect(!buttons.isEmpty && buttons.allSatisfy { !$0.refusesFirstResponder })

        let days = picker.dayButtons
        let third = try #require(days.first { $0.title == "3" })
        #expect(third.accessibilityLabel() == "Thursday, December 3, 2026")
        // With keyboard navigation on, the focus starts at the day chosen.
        if third.acceptsFirstResponder { #expect(picker.window.firstResponder === third) }

        func press(_ key: NSEvent.SpecialKey, on button: NSButton) throws {
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
                characters: String(Character(UnicodeScalar(key.rawValue)!)), charactersIgnoringModifiers: String(Character(UnicodeScalar(key.rawValue)!)),
                isARepeat: false, keyCode: 0
            ))
            button.keyDown(with: event)
        }
        // From the 3rd, the left arrow passes the 2nd, which has no recordings, to the 1st.
        if picker.window.makeFirstResponder(third) {
            try press(.leftArrow, on: third)
            #expect(picker.window.firstResponder === days.first { $0.title == "1" })
        }
        // Return chooses the hour in focus.
        let hours = picker.hourButtons
        let afternoon = try #require(hours.first { $0.isEnabled && $0 !== hours.first(where: \.isEnabled) })
        try press(.carriageReturn, on: afternoon)
        #expect(picker.jumps == [Self.date(12, 3, 14)])
    }

    /// In Japanese a day is written with a character after its number; the circles, the hours
    /// and the month's title are as wide as the widest of them in the language.
    @Test(.timeLimit(.minutes(1)), arguments: ["ja_JP", "ko_KR", "en_US"])
    func theTextFitsInTheLanguage(locale: String) async throws {
        let library = try await makeLibrary(frames: [Self.date(12, 31, 23, 30)])
        let picker = makePicker(library: library, date: Self.date(12, 31, 23, 30), now: Self.date(12, 31, 23, 45), locale: locale)
        try await waitForRecordings(picker)
        let calendar = Self.calendar(locale)
        let format = Date.FormatStyle(locale: calendar.locale!, calendar: calendar, timeZone: Self.zone)
        for button in picker.dayButtons + picker.hourButtons {
            // The widest weight a title is drawn in.
            let width = NSAttributedString(string: button.title, attributes: [.font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .semibold)]).size().width
            #expect(width <= button.frame.width, "\(button.title) is \(width) wide in \(button.frame.width)")
        }
        let month = try #require(picker.descendants(of: picker.controller.view).compactMap { $0 as? NSTextField }.first { $0.stringValue == Self.date(12, 1, 0).formatted(format.month(.wide).year()) })
        #expect(month.attributedStringValue.size().width <= month.frame.width)
    }

    /// The selected day stands over its hours, in the system's short form, and follows the
    /// day chosen; it fits its column in the language.
    @Test(.timeLimit(.minutes(1)), arguments: ["en_US", "ja_JP", "de_DE"])
    func theHoursSayWhichDayTheyAreOf(locale: String) async throws {
        let library = try await makeLibrary(frames: [Self.date(3, 7, 16, 10), Self.date(3, 8, 16, 40)])
        let picker = makePicker(library: library, date: Self.date(3, 7, 16, 10), now: Self.date(3, 20, 12), locale: locale)
        try await waitForRecordings(picker)
        let calendar = Self.calendar(locale)
        let format = Date.FormatStyle(locale: calendar.locale!, calendar: calendar, timeZone: Self.zone).month(.abbreviated).day()
        func label(_ day: Date) -> NSTextField? {
            picker.descendants(of: picker.controller.view).compactMap { $0 as? NSTextField }.first { $0.stringValue == day.formatted(format) }
        }
        let seventh = try #require(label(Self.date(3, 7, 0)))
        let list = try #require(picker.descendants(of: picker.controller.view).compactMap { $0 as? NSScrollView }.first)
        #expect(seventh.frame.maxY <= list.frame.minY && seventh.frame.minX >= list.frame.minX)
        #expect(seventh.attributedStringValue.size().width <= seventh.frame.width)
        let eighth = try #require(picker.dayButtons.first { $0.title == Self.date(3, 8, 0).formatted(Date.FormatStyle(locale: calendar.locale!, calendar: calendar, timeZone: Self.zone).day()) })
        eighth.sendAction(eighth.action, to: eighth.target)
        #expect(seventh.stringValue == Self.date(3, 8, 0).formatted(format))
    }
}
