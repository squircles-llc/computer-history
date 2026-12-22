import AppKit

/// The question that the timeline's "Delete Recordings…" asks: from when to when, and whether
/// to delete what was recorded then. One alert is both the choice and the confirmation, as in
/// Safari's "Clear History…".
@MainActor final class PeriodDeletionAlert: NSObject {
    let alert = NSAlert()
    let start = NSDatePicker()
    let end = NSDatePicker()
    private let deleteButton: NSButton
    private let now: Date

    /// How long before and after the moment shown the period first reaches.
    static let reach: TimeInterval = 5 * 60

    /// - Parameters:
    ///   - moment: The moment the timeline shows, about which the period is first set; `nil` at
    ///     "Now", for the last minutes.
    ///   - now: Nothing later can be chosen.
    init(around moment: Date?, now: Date, calendar: Calendar = .current) {
        self.now = now
        deleteButton = alert.addButton(withTitle: SystemString.delete.text)
        super.init()
        alert.addButton(withTitle: SystemString.cancel.text)
        deleteButton.hasDestructiveAction = true
        alert.messageText = String(localized: "Delete recordings from this period?", comment: "The title of the alert that the timeline’s command Delete Recordings… opens. Under it the user chooses when the period starts and ends.")
        alert.informativeText = String(localized: "Pictures of the screen, audio, text, transcripts, activity and markers will be deleted. You can’t undo this action.", comment: "The text of the alert that deletes the recordings of a period the user chooses.")

        // Whole minutes, as they are chosen: the period holds every minute it names.
        let last = Self.minute(of: now, roundedUp: true, calendar)
        for picker in [start, end] {
            picker.datePickerStyle = .textFieldAndStepper
            picker.datePickerElements = [.yearMonthDay, .hourMinute]
            picker.calendar = calendar
            picker.timeZone = calendar.timeZone
            picker.locale = calendar.locale
            picker.maxDate = last
            picker.target = self
            picker.action = #selector(periodDidChange)
            picker.sizeToFit()
        }
        start.dateValue = Self.minute(of: (moment ?? now).addingTimeInterval(moment == nil ? -2 * Self.reach : -Self.reach), roundedUp: false, calendar)
        end.dateValue = min(Self.minute(of: (moment ?? now).addingTimeInterval(moment == nil ? 0 : Self.reach), roundedUp: true, calendar), last)

        let labels = [
            NSTextField(labelWithString: String(localized: "From:", comment: "In the alert that deletes the recordings of a period: the label of when the period starts.")),
            NSTextField(labelWithString: String(localized: "To:", comment: "In the alert that deletes the recordings of a period: the label of when the period ends.")),
        ]
        for (label, picker) in zip(labels, [start, end]) { picker.setAccessibilityTitleUIElement(label) }
        let grid = NSGridView(views: [[labels[0], start], [labels[1], end]])
        grid.rowAlignment = .firstBaseline
        grid.column(at: 0).xPlacement = .trailing
        grid.frame.size = grid.fittingSize
        alert.accessoryView = grid
        alert.window.initialFirstResponder = start
        periodDidChange()
    }

    /// The period chosen, `nil` while it ends before it starts or has hardly begun.
    var period: DateInterval? {
        guard min(end.dateValue, now).timeIntervalSince(start.dateValue) >= Library.shortestStretch else { return nil }
        return DateInterval(start: start.dateValue, end: end.dateValue)
    }

    @objc private func periodDidChange() { deleteButton.isEnabled = period != nil }

    private static func minute(of date: Date, roundedUp: Bool, _ calendar: Calendar) -> Date {
        guard let minute = calendar.dateInterval(of: .minute, for: date) else { return date }
        return roundedUp && minute.start < date ? minute.end : minute.start
    }
}
