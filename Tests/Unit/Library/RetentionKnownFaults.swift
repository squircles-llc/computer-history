/// The checks of the retention oracle that fail today, each with what the user loses or can
/// still reach and how often it can happen. A check leaves this list in the change that
/// makes it hold.
enum RetentionKnownFaults {
    private static let oldKeys = RetentionFault(
        "The keys of a run of typing that went on across the boundary stay with the run, also those typed before the boundary: a run's text has no time for each key.", .everyDay
    )
    private static let reportAtDate = RetentionFault(
        "A report dated at the very first instant of the first day kept is refused, though that day is kept.", .everyDay
    )
    private static let travelWest = RetentionFault(
        "After travel west a later pass on the same day deletes the first hours of the day the alert said is kept.", .travelOrClock
    )
    private static let travelEast = RetentionFault(
        "After travel east a later pass leaves the last hours before the date the alert named until the next day.", .travelOrClock
    )
    private static let clockBack = RetentionFault(
        "With the clock set back, what is recorded under a time before the date is stored and shown until a later pass. Whether it should be is not decided.", .travelOrClock
    )

    static let all: [String: RetentionFault] = [
        "typing.crossing.oldKeys": oldKeys,
        "lateReport.event.atDate": reportAtDate,
        "travel.west": travelWest, "travel.east": travelEast,
        "clockBack.frame": clockBack, "clockBack.typing": clockBack, "clockBack.afterPass": clockBack,
    ]
}
