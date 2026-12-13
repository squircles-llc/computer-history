import AppKit

/// The contents of the "Jump to Date & Time" popover: a month calendar beside a list of
/// hours. Only days and hours that have recordings can be chosen.
///
/// The hours are the selected day's own: each starts where the calendar says one of that
/// day's hours starts, so a day on which the clocks change has 23 or 25 of them. Every
/// day, hour and chevron is in the key view loop; the arrow keys move between days and
/// between hours, and Return or Space chooses the one in focus.
final class DateJumpViewController: NSViewController {
    /// Called with the moment to show whenever the user picks a day or an hour.
    var onJump: ((Date) -> Void)?

    private let library: Library
    /// The calendar, time zone and locale the days and hours are counted and written in.
    private let calendar: Calendar
    /// The end of the timeline; nothing later can be chosen.
    private let now: Date
    private var selectedDate: Date
    /// The first day of the month on display.
    private var visibleMonth: Date
    /// Starts of the hours with recordings, for the days on display and the selected day.
    private var activeHours: Set<Date> = []
    /// Starts of the hours of the selected day, in order: one for each hour button.
    private var hourStarts: [Date] = []
    private var loadTask: Task<Void, Never>?

    private let monthLabel = NSTextField(labelWithString: "")
    /// The selected day, over its hours, so that it is plain whose hours they are.
    private let dayLabel = NSTextField(labelWithString: "")
    private lazy var previousButton = Self.makeChevron("chevron.backward", label: SystemString.previousMonth.text, target: self, action: #selector(showPreviousMonth))
    private lazy var nextButton = Self.makeChevron("chevron.forward", label: SystemString.nextMonth.text, target: self, action: #selector(showNextMonth))
    private var dayButtons: [SelectableButton] = []
    private var hourButtons: [SelectableButton] = []
    private let hourList = FlippedView()
    private let hourScrollView = NSScrollView()
    private var metrics = Metrics(dayWidth: 0, hourWidth: 0, monthWidth: 0, dayTitleWidth: 0)

    /// The sizes of the popover's parts. Those across are measured from the widest text they
    /// hold in the user's language, so a longer day, hour or month still fits.
    private struct Metrics {
        static let padding: CGFloat = 16
        static let headerHeight: CGFloat = 28
        static let weekdayHeight: CGFloat = 22
        static let hourHeight: CGFloat = 28
        static let columnSpacing: CGFloat = 12
        /// The width of a chevron's button, and of the space it keeps from the grid's edge.
        static let chevronWidth: CGFloat = 28
        static let chevronInset: CGFloat = 3
        /// The space around a day's number inside its circle, and between two circles.
        static let dayPadding: CGFloat = 11
        static let daySpacing: CGFloat = 6
        /// The space around an hour inside the list's column.
        static let hourPadding: CGFloat = 36
        /// The space between an hour's button and the list's edge, which the day's title keeps too.
        static let hourInset: CGFloat = 4

        /// The diameter of a day's circle.
        let daySize: CGFloat
        /// The width and height of a day's place in the grid.
        let cell: CGFloat
        let hourWidth: CGFloat

        init(dayWidth: CGFloat, hourWidth: CGFloat, monthWidth: CGFloat, dayTitleWidth: CGFloat) {
            daySize = (dayWidth + Self.dayPadding).rounded(.up)
            // The month's title stands between the chevrons, over the seven columns.
            let header = monthWidth + 2 * (Self.chevronWidth + Self.chevronInset + 1)
            cell = max(daySize + Self.daySpacing, (header / 7).rounded(.up))
            // The column also holds the selected day's title over the hours.
            self.hourWidth = max(hourWidth + Self.hourPadding, dayTitleWidth + 2 * Self.hourInset).rounded(.up)
        }

        var gridWidth: CGFloat { cell * 7 }
        var gridHeight: CGFloat { cell * 6 }
    }

    init(library: Library, date: Date, now: Date, calendar: Calendar) {
        self.library = library
        self.calendar = calendar
        self.now = now
        selectedDate = min(date, now)
        visibleMonth = calendar.dateInterval(of: .month, for: min(date, now))?.start ?? date
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: View

    override func loadView() {
        metrics = measure()
        let calendarHeight = Metrics.headerHeight + Metrics.weekdayHeight + metrics.gridHeight
        let size = NSSize(
            width: Metrics.padding * 2 + metrics.gridWidth + Metrics.columnSpacing + metrics.hourWidth,
            height: Metrics.padding * 2 + calendarHeight
        )
        let root = FlippedView(frame: NSRect(origin: .zero, size: size))

        // Header: the month, with chevrons to move between months.
        monthLabel.font = Self.monthFont
        monthLabel.alignment = .center
        let chevronSpace = Metrics.chevronInset + Metrics.chevronWidth + 1
        monthLabel.frame = NSRect(x: Metrics.padding + chevronSpace, y: Metrics.padding + 5, width: metrics.gridWidth - 2 * chevronSpace, height: 18)
        previousButton.frame = NSRect(x: Metrics.padding + Metrics.chevronInset, y: Metrics.padding, width: Metrics.chevronWidth, height: Metrics.headerHeight)
        nextButton.frame = NSRect(
            x: Metrics.padding + metrics.gridWidth - Metrics.chevronInset - Metrics.chevronWidth, y: Metrics.padding,
            width: Metrics.chevronWidth, height: Metrics.headerHeight
        )
        // Over the hours, on the month's line: the day they are of.
        dayLabel.font = Self.monthFont
        dayLabel.alignment = .center
        dayLabel.frame = NSRect(
            x: Metrics.padding + metrics.gridWidth + Metrics.columnSpacing + Metrics.hourInset, y: Metrics.padding + 5,
            width: metrics.hourWidth - 2 * Metrics.hourInset, height: 18
        )
        root.subviews = [monthLabel, previousButton, nextButton, dayLabel]

        // Weekday initials, starting on the calendar's first weekday.
        let symbols = calendar.veryShortStandaloneWeekdaySymbols
        for column in 0..<7 {
            let label = NSTextField(labelWithString: symbols[(calendar.firstWeekday - 1 + column) % 7])
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
            label.textColor = .tertiaryLabelColor
            label.alignment = .center
            label.frame = NSRect(
                x: Metrics.padding + CGFloat(column) * metrics.cell, y: Metrics.padding + Metrics.headerHeight + 3,
                width: metrics.cell, height: 16
            )
            root.addSubview(label)
        }

        // Six weeks of days.
        let gridTop = Metrics.padding + Metrics.headerHeight + Metrics.weekdayHeight
        let inset = (metrics.cell - metrics.daySize) / 2
        for index in 0..<42 {
            let button = SelectableButton(target: self, action: #selector(dayPressed(_:)))
            button.tag = index
            button.onArrowKey = { [weak self] in self?.moveFocus(from: $0, by: $1) }
            button.frame = NSRect(
                x: Metrics.padding + CGFloat(index % 7) * metrics.cell + inset,
                y: gridTop + CGFloat(index / 7) * metrics.cell + inset, width: metrics.daySize, height: metrics.daySize
            )
            button.layer?.cornerRadius = metrics.daySize / 2
            dayButtons.append(button)
            root.addSubview(button)
        }

        // The hours of the selected day, in a list that scrolls.
        hourScrollView.documentView = hourList
        hourScrollView.drawsBackground = false
        hourScrollView.hasVerticalScroller = true
        hourScrollView.scrollerStyle = .overlay
        // The list runs from under the day's title to the popover's bottom edge, so hours
        // scroll out of sight at the title's line and at the popover's own edge instead of
        // being cut off in mid-air. An inset keeps the last hour clear of the edge at rest.
        hourScrollView.automaticallyAdjustsContentInsets = false
        hourScrollView.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: Metrics.padding, right: 0)
        let listTop = Metrics.padding + Metrics.headerHeight
        hourScrollView.frame = NSRect(
            x: Metrics.padding + metrics.gridWidth + Metrics.columnSpacing, y: listTop,
            width: metrics.hourWidth + Metrics.padding, height: size.height - listTop
        )
        root.addSubview(hourScrollView)

        let divider = NSBox(frame: NSRect(
            x: hourScrollView.frame.minX - Metrics.columnSpacing / 2, y: 0, width: 1, height: size.height
        ))
        divider.boxType = .separator
        root.addSubview(divider)

        // The places above are for a language written from left to right; in one written from
        // right to left the popover is their mirror image, as Calendar's is: the week runs
        // from the right and the hours stand at the left.
        if root.userInterfaceLayoutDirection == .rightToLeft {
            for subview in root.subviews { subview.frame.origin.x = size.width - subview.frame.maxX }
        }

        view = root
        preferredContentSize = size
        showHours(ofDayOf: selectedDate)
    }

    override func viewWillAppear() {
        super.viewWillAppear()
        update()
        reloadActiveHours()
        scrollToSelectedHour()
    }

    private static func makeChevron(_ symbolName: String, label: String, target: AnyObject, action: Selector) -> NSButton {
        let button = NSButton(
            image: NSImage(systemSymbolName: symbolName, accessibilityDescription: label)!, target: target, action: action
        )
        button.isBordered = false
        button.symbolConfiguration = .init(pointSize: 12, weight: .semibold)
        button.contentTintColor = .secondaryLabelColor
        return button
    }

    private static let monthFont = NSFont.systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)

    /// The widths of the widest day, hour and month this calendar writes.
    private func measure() -> Metrics {
        func width(_ text: String, _ font: NSFont) -> CGFloat {
            NSAttributedString(string: text, attributes: [.font: font]).size().width
        }
        let year = calendar.dateInterval(of: .year, for: visibleMonth) ?? DateInterval(start: visibleMonth, duration: 0)
        var days: [Date] = []
        calendar.enumerateDates(startingAfter: year.start.addingTimeInterval(-1), matching: DateComponents(hour: 0, minute: 0, second: 0), matchingPolicy: .nextTime) { date, _, stop in
            guard let date, date < year.end else { return stop = true }
            days.append(date)
        }
        var months: [Date] = []
        calendar.enumerateDates(startingAfter: year.start.addingTimeInterval(-1), matching: DateComponents(day: 1, hour: 0, minute: 0, second: 0), matchingPolicy: .nextTime) { date, _, stop in
            guard let date, date < year.end else { return stop = true }
            months.append(date)
        }
        // A selected or emphasized title is semibold, its widest weight.
        let titleFont = SelectableButton.font(weight: .semibold)
        return Metrics(
            dayWidth: days.map { width(dayTitle($0), titleFont) }.max() ?? 0,
            // With the time zone's name, the longest form an hour's title takes.
            hourWidth: hours(ofDayOf: now).map { width(zonedHourTitle($0), titleFont) }.max() ?? 0,
            monthWidth: months.map { width(monthTitle($0), Self.monthFont) }.max() ?? 0,
            // With its year, the longest form the title takes.
            dayTitleWidth: days.map { width($0.formatted(format.month(.abbreviated).day().year()), Self.monthFont) }.max() ?? 0
        )
    }

    // MARK: Dates

    private var format: Date.FormatStyle {
        Date.FormatStyle(locale: calendar.locale ?? .autoupdatingCurrent, calendar: calendar, timeZone: calendar.timeZone)
    }

    private func dayTitle(_ day: Date) -> String { day.formatted(format.day()) }
    private func hourTitle(_ hour: Date) -> String { hour.formatted(format.hour()) }
    /// An hour with its time zone's short name ("1 AM PDT"), as the system tells apart the two
    /// hours of the same name on the day the clocks go back.
    private func zonedHourTitle(_ hour: Date) -> String { hour.formatted(format.hour().timeZone(.specificName(.short))) }

    /// The titles of the hours of a day: each its hour, and an hour the day has twice with its
    /// time zone's name.
    private func hourTitles(_ starts: [Date]) -> [String] {
        let titles = starts.map(hourTitle)
        let repeated = Set(Dictionary(grouping: titles, by: { $0 }).filter { $0.value.count > 1 }.keys)
        return zip(starts, titles).map { repeated.contains($1) ? zonedHourTitle($0) : $1 }
    }
    private func monthTitle(_ month: Date) -> String { month.formatted(format.month(.wide).year()) }
    /// The selected day over its hours, as the system writes a date in short: "Dec 11", with
    /// the year once it is not this year's.
    private func selectedDayTitle(_ day: Date) -> String {
        let style = format.month(.abbreviated).day()
        return day.formatted(calendar.isDate(day, equalTo: now, toGranularity: .year) ? style : style.year())
    }

    /// The first day shown in the grid: the start of the week containing the first of the month.
    private var gridStart: Date {
        let weekday = calendar.component(.weekday, from: visibleMonth)
        let leading = (weekday - calendar.firstWeekday + 7) % 7
        return calendar.date(byAdding: .day, value: -leading, to: visibleMonth) ?? visibleMonth
    }

    private func day(at index: Int) -> Date {
        calendar.date(byAdding: .day, value: index, to: gridStart) ?? gridStart
    }

    private func hasRecordings(onDay day: Date) -> Bool {
        activeHours.contains { calendar.isDate($0, inSameDayAs: day) }
    }

    /// The starts of the hours of the day that holds `date`: each hour's start is an hour of
    /// time after the one before, from the day's start to its end.
    private func hours(ofDayOf date: Date) -> [Date] {
        guard let day = calendar.dateInterval(of: .day, for: date) else { return [] }
        var starts: [Date] = []
        var start = day.start
        while start < day.end {
            starts.append(start)
            guard let next = calendar.date(byAdding: .hour, value: 1, to: start), next > start else { break }
            start = next
        }
        return starts
    }

    /// The index of the hour that holds `selectedDate`.
    private var selectedHourIndex: Int? {
        hourStarts.lastIndex { $0 <= selectedDate }
    }

    /// Loads which hours have recordings, for the days on display and the selected day.
    private func reloadActiveHours() {
        loadTask?.cancel()
        let gridRange = (gridStart, day(at: 42))
        let selectedDay = calendar.startOfDay(for: selectedDate)
        let selectedRange = (selectedDay, calendar.date(byAdding: .day, value: 1, to: selectedDay) ?? selectedDay)
        let timeZone = calendar.timeZone
        // Hour queries exclude their end. Include a recording at the exact
        // moment the picker opened, even when it starts a new hour.
        let limit = Date(timeIntervalSince1970: now.timeIntervalSince1970.nextUp)
        loadTask = Task {
            var hours: Set<Date> = []
            for range in [gridRange, selectedRange] {
                hours.formUnion((try? await library.activeHours(from: range.0, to: min(range.1, limit), timeZone: timeZone)) ?? [])
            }
            guard !Task.isCancelled else { return }
            let isFirstLoad = activeHours.isEmpty
            activeHours = hours
            update()
            // With keyboard navigation on, the focus starts at the day chosen, as in the system's
            // calendar, once that day can be chosen; not at the chevron that comes first.
            if isFirstLoad, let day = dayButtons.first(where: \.isSelected), let window = view.window,
               !(window.firstResponder is SelectableButton) {
                window.makeFirstResponder(day)
            }
        }
    }

    // MARK: Appearance

    /// Puts a button in the list for each hour of the day that holds `date`, when the list
    /// holds another day's.
    private func showHours(ofDayOf date: Date) {
        let starts = hours(ofDayOf: date)
        guard starts != hourStarts else { return }
        hourStarts = starts
        hourButtons.forEach { $0.removeFromSuperview() }
        let titles = hourTitles(starts)
        hourButtons = starts.enumerated().map { index, start in
            let button = SelectableButton(target: self, action: #selector(hourPressed(_:)))
            button.tag = index
            button.title = titles[index]
            button.onArrowKey = { [weak self] in self?.moveFocus(from: $0, by: $1) }
            button.frame = NSRect(
                x: Metrics.hourInset, y: CGFloat(index) * Metrics.hourHeight + 2, width: metrics.hourWidth - 2 * Metrics.hourInset, height: Metrics.hourHeight - 4
            )
            button.layer?.cornerRadius = (Metrics.hourHeight - 4) / 2
            hourList.addSubview(button)
            return button
        }
        hourList.frame = NSRect(x: 0, y: 0, width: metrics.hourWidth, height: Metrics.hourHeight * CGFloat(starts.count))
    }

    private func update() {
        monthLabel.stringValue = monthTitle(visibleMonth)
        let currentMonth = calendar.dateInterval(of: .month, for: now)?.start ?? now
        nextButton.isEnabled = visibleMonth < currentMonth

        let dateFormat = format.weekday(.wide).day().month(.wide).year()
        for (index, button) in dayButtons.enumerated() {
            let day = day(at: index)
            let isInMonth = calendar.isDate(day, equalTo: visibleMonth, toGranularity: .month)
            button.title = dayTitle(day)
            // VoiceOver says the whole date: the number alone does not say which day it is.
            button.setAccessibilityLabel(day.formatted(dateFormat))
            // Days of neighboring months are left out, so each month reads as its own page.
            button.isHidden = !isInMonth
            button.isEnabled = hasRecordings(onDay: day)
            button.isSelected = calendar.isDate(day, inSameDayAs: selectedDate)
            button.isEmphasized = calendar.isDate(day, inSameDayAs: now)
        }
        showHours(ofDayOf: selectedDate)
        dayLabel.stringValue = selectedDayTitle(selectedDate)
        let selectedHour = selectedHourIndex
        for (index, button) in hourButtons.enumerated() {
            button.isEnabled = activeHours.contains(hourStarts[index])
            button.isSelected = index == selectedHour
        }
    }

    private func scrollToSelectedHour() {
        let index = selectedHourIndex ?? 0
        // Scroll positions run from minus the top inset to the content height plus the
        // bottom inset, less what is visible.
        let visibleHeight = hourScrollView.contentSize.height
        let y = CGFloat(index) * Metrics.hourHeight - (visibleHeight - Metrics.hourHeight) / 2
        let minimum: CGFloat = 0
        let maximum = max(Metrics.hourHeight * CGFloat(hourStarts.count) + Metrics.padding - visibleHeight, minimum)
        hourScrollView.contentView.scroll(to: NSPoint(x: 0, y: min(max(y, minimum), maximum)))
        hourScrollView.reflectScrolledClipView(hourScrollView.contentView)
    }

    // MARK: Keyboard

    /// Moves the focus from a day to the nearest day that can be chosen in the arrow's
    /// direction (a week for up and down), or from an hour to the nearest hour that can be
    /// chosen above or below it.
    private func moveFocus(from button: SelectableButton, by key: NSEvent.SpecialKey) {
        let buttons: [SelectableButton]
        let step: Int
        if dayButtons.contains(button) {
            // The week runs the way the language is written.
            let forward = view.userInterfaceLayoutDirection == .rightToLeft ? NSEvent.SpecialKey.leftArrow : .rightArrow
            buttons = dayButtons
            step = switch key {
            case .upArrow: -7
            case .downArrow: 7
            case forward: 1
            default: -1
            }
        } else {
            guard key == .upArrow || key == .downArrow else { return }
            buttons = hourButtons
            step = key == .upArrow ? -1 : 1
        }
        var index = button.tag + step
        while buttons.indices.contains(index) {
            let candidate = buttons[index]
            if !candidate.isHidden, candidate.isEnabled {
                if view.window?.makeFirstResponder(candidate) == true, !dayButtons.contains(candidate) {
                    hourList.scrollToVisible(candidate.frame)
                }
                return
            }
            index += step
        }
        NSSound.beep()
    }

    // MARK: Actions

    @objc private func showPreviousMonth() {
        showMonth(byAdding: -1)
    }

    @objc private func showNextMonth() {
        showMonth(byAdding: 1)
    }

    private func showMonth(byAdding months: Int) {
        visibleMonth = calendar.date(byAdding: .month, value: months, to: visibleMonth) ?? visibleMonth
        update()
        reloadActiveHours()
    }

    @objc private func dayPressed(_ sender: NSButton) {
        let day = day(at: sender.tag)
        // Keep the hour of the day when that hour was recorded; otherwise start at the day's first recording.
        let hour = calendar.component(.hour, from: selectedDate)
        let starts = hours(ofDayOf: day).filter { activeHours.contains($0) }
        select(starts.first { calendar.component(.hour, from: $0) == hour } ?? starts.first ?? day)
        reloadActiveHours()
        scrollToSelectedHour()
    }

    @objc private func hourPressed(_ sender: NSButton) {
        select(hourStarts[sender.tag])
    }

    private func select(_ date: Date) {
        selectedDate = min(date, now)
        update()
        onJump?(selectedDate)
    }
}

/// A borderless text button that can be shown as selected (filled with the accent color)
/// or emphasized (accent-colored text, used for today). In focus, it hands the arrow keys to
/// `onArrowKey`, and Return presses it, as Space does.
private final class SelectableButton: NSButton {
    var isSelected = false { didSet { updateAppearance() } }
    var isEmphasized = false { didSet { updateAppearance() } }
    /// Moves the focus on from this button by an arrow key.
    var onArrowKey: ((SelectableButton, NSEvent.SpecialKey) -> Void)?
    override var isEnabled: Bool { didSet { updateAppearance() } }
    override var title: String { didSet { updateAppearance() } }

    convenience init(target: AnyObject, action: Selector) {
        self.init(title: "", target: target, action: action)
        isBordered = false
        wantsLayer = true
        setButtonType(.momentaryChange)
    }

    static func font(weight: NSFont.Weight) -> NSFont {
        .monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: weight)
    }

    override func keyDown(with event: NSEvent) {
        switch event.specialKey {
        case .carriageReturn?, .enter?:
            performClick(nil)
        case let key? where [.leftArrow, .rightArrow, .upArrow, .downArrow].contains(key):
            onArrowKey?(self, key)
        default:
            super.keyDown(with: event)
        }
    }

    private func updateAppearance() {
        let color: NSColor = if isSelected {
            AccentContent.color(in: effectiveAppearance)
        } else if !isEnabled {
            .tertiaryLabelColor
        } else if isEmphasized {
            .controlAccentColor
        } else {
            .labelColor
        }
        let weight: NSFont.Weight = isSelected || isEmphasized ? .semibold : .regular
        attributedTitle = NSAttributedString(string: title, attributes: [.foregroundColor: color, .font: Self.font(weight: weight)])
        layer?.backgroundColor = isSelected ? NSColor.controlAccentColor.cgColor : nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }

    // The focus ring follows the button's own shape, a circle or a capsule, as the selection does.
    override var focusRingMaskBounds: NSRect { bounds }

    override func drawFocusRingMask() {
        let radius = layer?.cornerRadius ?? 0
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
    }
}
