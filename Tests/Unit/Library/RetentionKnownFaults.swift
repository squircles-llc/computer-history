/// The checks of the retention oracle that fail today, each with what the user loses or can
/// still reach and how often it can happen. A check leaves this list in the change that
/// makes it hold.
enum RetentionKnownFaults {
    private static let oldPictures = RetentionFault(
        "The pictures of the movie that was being recorded at the date stay from before the date, up to five minutes of them: they are shown, found by their text and open in the timeline.", .everyDay
    )
    private static let oldStart = RetentionFault(
        "The timeline and the statistics begin before the date, at the first picture or sound that stayed.", .everyDay
    )
    private static let oldWindow = RetentionFault(
        "A window that closed before the date stays with its title, and is found by it, while a picture from before the date that stayed shows it.", .everyDay
    )
    private static let oldSound = RetentionFault(
        "A sound that was being recorded at the date stays whole and plays from before the date; a sound has no longest length.", .everyDay
    )
    private static let soundAtDate = RetentionFault(
        "A sound that ended at the very date stays and plays, though all of it is from before the date.", .everyDay
    )
    private static let oldWords = RetentionFault(
        "A sentence that was being said at the date stays whole: its words from before the date are read and played.", .everyDay
    )
    private static let unfoundSpeech = RetentionFault(
        "A sentence said after the date is no longer found by search when the screen had not changed since before the date: the picture that showed then is gone.", .everyDay
    )
    private static let lostTyping = RetentionFault(
        "What was typed after the date in a run of typing that began before it is lost with the run.", .everyDay
    )
    private static let oldStretch = RetentionFault(
        "A window, a text of a window or a state that held across the date is shown as beginning before the date.", .everyDay
    )
    private static let stateAtDate = RetentionFault(
        "A state that ended at the very date stays, and all of it is from before the date.", .everyDay
    )
    private static let oldReport = RetentionFault(
        "A Focus or a call that the system reported before the date is shown from before the date on, though the report is deleted.", .everyDay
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
        "movie.crossing.oldFrames": oldPictures, "movie.crossing.oldText": oldPictures, "movie.crossing.file": oldPictures,
        "marker.besideOldFrame": oldPictures, "rows.frames": oldPictures, "rows.markers": oldPictures, "start.moment": oldPictures,
        "start.statistics": oldStart, "start.firstRecorded": oldStart, "start.hours": oldStart, "start.statistics.sound": oldStart,
        "window.old.gone": oldWindow, "window.old.title": oldWindow, "window.old.storedTitle": oldWindow, "rows.windows": oldWindow,
        "sound.crossing.start": oldSound, "sound.crossing.file": oldSound, "rows.sounds": oldSound,
        "sound.endsAtDate.gone": soundAtDate, "sound.endsAtDate.file": soundAtDate,
        "speech.crossing.oldWordsShown": oldWords, "speech.crossing.start": oldWords, "speech.played": oldWords, "rows.speech": oldWords,
        "speech.crossing.keptWordsFound": unfoundSpeech,
        "typing.crossing.keptKeys": lostTyping,
        "window.crossing.start": oldStretch, "window.open.start": oldStretch, "windowText.crossing.start": oldStretch,
        "state.endsAtDate": stateAtDate, "state.crossing.start": oldStretch, "generated.states.start": oldStretch, "state.open.start": oldStretch, "rows.states": oldStretch,
        "report.focus.unknown": oldReport, "report.shared.start": oldReport, "rows.reports": oldReport,
        "lateReport.event.atDate": reportAtDate,
        "travel.west": travelWest, "travel.east": travelEast,
        "clockBack.frame": clockBack, "clockBack.typing": clockBack, "clockBack.afterPass": clockBack,
    ]
}
