import AppKit

/// The contents of the "Jump to Date & Time" popover: a month calendar beside a list of
/// hours. Only days and hours that have recordings can be chosen.
final class DateJumpViewController: NSViewController {
    /// Called with the moment to show whenever the user picks a day or an hour.
    var onJump: ((Date) -> Void)?

    private let library: Library
    private let calendar = Calendar.current
    /// The end of the timeline; nothing later can be chosen.
    private let now: Date
    private var selectedDate: Date
    /// The first day of the month on display.
    private var visibleMonth: Date
    /// Starts of the hours with recordings, for the days on display and the selected day.
    private var activeHours: Set<Date> = []
    private var loadTask: Task<Void, Never>?

    private let monthLabel = NSTextField(labelWithString: "")
    private lazy var previousButton = Self.makeChevron("chevron.backward", label: SystemString.previousMonth.text, target: self, action: #selector(showPreviousMonth))
    private lazy var nextButton = Self.makeChevron("chevron.forward", label: SystemString.nextMonth.text, target: self, action: #selector(showNextMonth))
    private var dayButtons: [SelectableButton] = []
    private var hourButtons: [SelectableButton] = []
    private let hourScrollView = NSScrollView()

    private enum Metrics {
        static let padding: CGFloat = 16
        static let cell: CGFloat = 34
        static let daySize: CGFloat = 28
        static let headerHeight: CGFloat = 28
        static let weekdayHeight: CGFloat = 22
        static let hourWidth: CGFloat = 76
        static let hourHeight: CGFloat = 28
        static let columnSpacing: CGFloat = 12
        static let gridWidth = cell * 7
        static let gridHeight = cell * 6
    }

    init(library: Library, date: Date, now: Date) {
        self.library = library
        self.now = now
        selectedDate = min(date, now)
        visibleMonth = Calendar.current.dateInterval(of: .month, for: min(date, now))?.start ?? date
        super.init(nibName: nil, bundle: nil)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: View

    override func loadView() {
        let calendarHeight = Metrics.headerHeight + Metrics.weekdayHeight + Metrics.gridHeight
        let size = NSSize(
            width: Metrics.padding * 2 + Metrics.gridWidth + Metrics.columnSpacing + Metrics.hourWidth,
            height: Metrics.padding * 2 + calendarHeight
        )
        let root = FlippedView(frame: NSRect(origin: .zero, size: size))

        // Header: the month, with chevrons to move between months.
        monthLabel.font = .systemFont(ofSize: NSFont.systemFontSize, weight: .semibold)
        monthLabel.alignment = .center
        monthLabel.frame = NSRect(x: Metrics.padding + 32, y: Metrics.padding + 5, width: Metrics.gridWidth - 64, height: 18)
        previousButton.frame = NSRect(x: Metrics.padding + 3, y: Metrics.padding, width: 28, height: Metrics.headerHeight)
        nextButton.frame = NSRect(x: Metrics.padding + Metrics.gridWidth - 31, y: Metrics.padding, width: 28, height: Metrics.headerHeight)
        root.subviews = [monthLabel, previousButton, nextButton]

        // Weekday initials, starting on the calendar's first weekday.
        let symbols = calendar.veryShortStandaloneWeekdaySymbols
        for column in 0..<7 {
            let label = NSTextField(labelWithString: symbols[(calendar.firstWeekday - 1 + column) % 7])
            label.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
            label.textColor = .tertiaryLabelColor
            label.alignment = .center
            label.frame = NSRect(
                x: Metrics.padding + CGFloat(column) * Metrics.cell, y: Metrics.padding + Metrics.headerHeight + 3,
                width: Metrics.cell, height: 16
            )
            root.addSubview(label)
        }

        // Six weeks of days.
        let gridTop = Metrics.padding + Metrics.headerHeight + Metrics.weekdayHeight
        let inset = (Metrics.cell - Metrics.daySize) / 2
        for index in 0..<42 {
            let button = SelectableButton(target: self, action: #selector(dayPressed(_:)))
            button.tag = index
            button.frame = NSRect(
                x: Metrics.padding + CGFloat(index % 7) * Metrics.cell + inset,
                y: gridTop + CGFloat(index / 7) * Metrics.cell + inset, width: Metrics.daySize, height: Metrics.daySize
            )
            button.layer?.cornerRadius = Metrics.daySize / 2
            dayButtons.append(button)
            root.addSubview(button)
        }

        // The hours of the selected day, in a list that scrolls.
        let hourList = FlippedView(frame: NSRect(x: 0, y: 0, width: Metrics.hourWidth, height: Metrics.hourHeight * 24))
        let midnight = calendar.startOfDay(for: now)
        for hour in 0..<24 {
            let button = SelectableButton(target: self, action: #selector(hourPressed(_:)))
            button.tag = hour
            let date = calendar.date(byAdding: .hour, value: hour, to: midnight) ?? midnight
            button.title = date.formatted(.dateTime.hour())
            button.frame = NSRect(x: 4, y: CGFloat(hour) * Metrics.hourHeight + 2, width: Metrics.hourWidth - 8, height: Metrics.hourHeight - 4)
            button.layer?.cornerRadius = (Metrics.hourHeight - 4) / 2
            hourButtons.append(button)
            hourList.addSubview(button)
        }
        hourScrollView.documentView = hourList
        hourScrollView.drawsBackground = false
        hourScrollView.hasVerticalScroller = true
        hourScrollView.scrollerStyle = .overlay
        // The list runs the full height of the popover, so hours scroll out of sight at the
        // popover's own edge instead of being cut off in mid-air. Insets keep the first and
        // last hours clear of that edge at rest.
        hourScrollView.automaticallyAdjustsContentInsets = false
        hourScrollView.contentInsets = NSEdgeInsets(top: Metrics.padding, left: 0, bottom: Metrics.padding, right: 0)
        hourScrollView.frame = NSRect(
            x: Metrics.padding + Metrics.gridWidth + Metrics.columnSpacing, y: 0,
            width: Metrics.hourWidth + Metrics.padding, height: size.height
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
        // Pointer-driven; keeping focus off it avoids a focus highlight when the popover opens.
        button.refusesFirstResponder = true
        return button
    }

    // MARK: Dates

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

    private func hourStart(_ hour: Int, onDayOf date: Date) -> Date {
        calendar.date(byAdding: .hour, value: hour, to: calendar.startOfDay(for: date)) ?? date
    }

    /// Loads which hours have recordings, for the days on display and the selected day.
    private func reloadActiveHours() {
        loadTask?.cancel()
        let gridRange = (gridStart, day(at: 42))
        let selectedDay = calendar.startOfDay(for: selectedDate)
        let selectedRange = (selectedDay, calendar.date(byAdding: .day, value: 1, to: selectedDay) ?? selectedDay)
        loadTask = Task {
            var hours: Set<Date> = []
            for range in [gridRange, selectedRange] {
                hours.formUnion((try? await library.activeHours(from: range.0, to: range.1)) ?? [])
            }
            guard !Task.isCancelled else { return }
            activeHours = hours
            update()
        }
    }

    // MARK: Appearance

    private func update() {
        monthLabel.stringValue = visibleMonth.formatted(.dateTime.month(.wide).year())
        let currentMonth = calendar.dateInterval(of: .month, for: now)?.start ?? now
        nextButton.isEnabled = visibleMonth < currentMonth

        for (index, button) in dayButtons.enumerated() {
            let day = day(at: index)
            let isInMonth = calendar.isDate(day, equalTo: visibleMonth, toGranularity: .month)
            button.title = day.formatted(Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone).day())
            // Days of neighboring months are left out, so each month reads as its own page.
            button.isHidden = !isInMonth
            button.isEnabled = hasRecordings(onDay: day)
            button.isSelected = calendar.isDate(day, inSameDayAs: selectedDate)
            button.isEmphasized = calendar.isDate(day, inSameDayAs: now)
        }
        let selectedHour = calendar.component(.hour, from: selectedDate)
        for (hour, button) in hourButtons.enumerated() {
            button.isEnabled = activeHours.contains(hourStart(hour, onDayOf: selectedDate))
            button.isSelected = hour == selectedHour
        }
    }

    private func scrollToSelectedHour() {
        let hour = calendar.component(.hour, from: selectedDate)
        // Scroll positions run from minus the top inset to the content height plus the
        // bottom inset, less what is visible.
        let visibleHeight = hourScrollView.contentSize.height
        let y = CGFloat(hour) * Metrics.hourHeight - (visibleHeight - Metrics.hourHeight) / 2
        let minimum = -Metrics.padding
        let maximum = max(Metrics.hourHeight * 24 + Metrics.padding - visibleHeight, minimum)
        hourScrollView.contentView.scroll(to: NSPoint(x: 0, y: min(max(y, minimum), maximum)))
        hourScrollView.reflectScrolledClipView(hourScrollView.contentView)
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
        // Keep the time of day when that hour was recorded; otherwise start at the day's first recording.
        let sameHour = hourStart(calendar.component(.hour, from: selectedDate), onDayOf: day)
        let firstHour = activeHours.filter { calendar.isDate($0, inSameDayAs: day) }.min()
        select(activeHours.contains(sameHour) ? sameHour : firstHour ?? day)
        reloadActiveHours()
        scrollToSelectedHour()
    }

    @objc private func hourPressed(_ sender: NSButton) {
        select(hourStart(sender.tag, onDayOf: selectedDate))
    }

    private func select(_ date: Date) {
        selectedDate = min(date, now)
        update()
        onJump?(selectedDate)
    }
}

/// A borderless text button that can be shown as selected (filled with the accent color)
/// or emphasized (accent-colored text, used for today).
private final class SelectableButton: NSButton {
    var isSelected = false { didSet { updateAppearance() } }
    var isEmphasized = false { didSet { updateAppearance() } }
    override var isEnabled: Bool { didSet { updateAppearance() } }
    override var title: String { didSet { updateAppearance() } }

    convenience init(target: AnyObject, action: Selector) {
        self.init(title: "", target: target, action: action)
        isBordered = false
        wantsLayer = true
        setButtonType(.momentaryChange)
        refusesFirstResponder = true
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
        attributedTitle = NSAttributedString(string: title, attributes: [
            .foregroundColor: color, .font: NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: weight),
        ])
        layer?.backgroundColor = isSelected ? NSColor.controlAccentColor.cgColor : nil
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        updateAppearance()
    }
}
