import Foundation

/// The form of each tool's answer, as JSON Schema: what a field holds is described where the
/// field is. A client can check answers against it, and some show it to their model. Others do
/// not, so nothing that is needed to understand an answer is said here alone: the tool's
/// description or the answer itself says it too.
///
/// Only what is always there is required, and fields that are not named here are allowed, so
/// that a client that kept an older form accepts a newer answer. Nothing is said once for
/// several places (`$defs`): the models are not shown the descriptions in there.
nonisolated enum AgentAnswerForm {
    private static func text(_ description: String) -> JSONValue { ["type": "string", "description": .string(description)] }
    private static func optionalText(_ description: String) -> JSONValue { ["type": ["string", "null"], "description": .string(description)] }
    private static func number(_ description: String) -> JSONValue { ["type": "number", "description": .string(description)] }
    private static func flag(_ description: String) -> JSONValue { ["type": "boolean", "description": .string(description)] }

    private static func object(_ properties: [String: JSONValue], required: [JSONValue] = [], _ description: String? = nil) -> JSONValue {
        var form: [String: JSONValue] = ["type": "object", "properties": .object(properties)]
        if !required.isEmpty { form["required"] = .array(required) }
        form["description"] = description.map(JSONValue.string)
        return .object(form)
    }

    private static func list(_ items: JSONValue, _ description: String) -> JSONValue {
        ["type": "array", "items": items, "description": .string(description)]
    }

    private static func rectangle(_ description: String) -> JSONValue {
        ["type": "array", "items": ["type": "number"], "minItems": 4, "maxItems": 4, "description": .string(description)]
    }

    private static let source = text("Where the text comes from: picture when it was read in a picture, so letters can be misread; app when the app itself gave it.")

    private static let passages = list(object([
        "part": text("Where on the screen: frontWindow, elsewhere, title, address, document, speech or playing."),
        "text": text("The lines, in reading order."),
    ], required: ["part", "text"]), "The text, by part of the screen.")

    private static let cutText = text("Given when the text is not whole here: which of its characters are given, how long it is, and with which textFrom to ask for the rest.")

    private static let shortened = text("Given when a text or a list of this record is not whole here: which one, which of its characters or items are given, and how to read on.")

    /// A span or an event. Which fields one has depends on its kind.
    private static let record = object([
        "kind": text("What it is: window, picture, sound, speech, unavailable (not recorded, with the reason in value), or a kind of state or event."),
        "time": text("When an event took place or a picture was taken."),
        "start": text("When it began."),
        "end": optionalText("When it ended; null while it still goes on."),
        "within": number("Start and end can be off by up to so many seconds."),
        "held": flag("False for a state that was near the moment and did not hold at it."),
        "link": text("Names this span; give it to moment."),
        "moment": text("The link of a picture: give it to moment for what the picture shows."),
        "app": text("The app's name."),
        "bundleID": text("The app's bundle identifier."),
        "window": text("The window's title."),
        "url": text("The address of the page in the window."),
        "document": text("The document of the window."),
        "front": flag("Whether the window was the one in front."),
        "displayID": number("The display it was on."),
        "display": text("That display's name."),
        "otherDisplayIDs": list(["type": "number"], "Other displays the window reached into."),
        "frame": rectangle("x, y, width, height in points, from the top left of the main display."),
        "identifier": text("What the record is about, such as a device or a source."),
        "value": ["description": "What else the record holds, by its kind."],
        "text": ["description": "The words that were said."],
        "track": text("Which sound was recorded: the microphone, or what apps played."),
        "transcribed": flag("Whether the sound's words are in speech. When false, nothing can be told of what was said."),
        "reason": text("Why a sound is not transcribed."),
        "source": text("The part of macOS that reported a record of another device, or of this Mac's past."),
        "device": ["type": ["object", "null"], "description": "The device macOS reported it of, as in devices."],
        "cut": shortened,
    ], required: ["kind"])

    private static let period = object([
        "from": text("The start of the period."), "to": text("The end of the period."),
        "items": list(record, "What happened, in order."),
        "truncated": text("Given when there are more items: from which time to ask again."),
    ], required: ["from", "to", "items"])

    static let timeline = period

    static let search = object([
        "correction": object([
            "typed": text("The words as typed."), "added": text("The corrected words searched as well."),
            "reason": text("Why the search added these words."),
        ], required: ["typed", "added", "reason"], "Given when the first results are for a corrected spelling."),
        "results": list(object([
            "time": text("When it was on screen, said or sent."),
            "moment": text("Link of that time: give it to moment."),
            "app": text("The app in front."), "bundleID": text("Its bundle identifier."),
            "window": optionalText("The title of the window in front."), "url": optionalText("The address of the page in it."),
            "displayID": ["type": ["number", "null"], "description": "The display of the picture."],
            "passage": object([
                "link": text("Names this text wherever it was; give it to moment."), "text": text("The lines, in reading order."),
                "cut": text("Given when this is a part of a longer text: how long that is, and how to get it."),
            ], required: ["link", "text"], "The text that led to the result, or the part of it that holds the words."),
            "cut": shortened,
            "foundBy": text("speech when it was said; picture when it was found by what the picture shows. Otherwise by its text."),
            "playbackBundleID": text("The app that played the words that were said."),
            "judgedClose": flag("Whether a model judged the result to answer the query."),
            "nameMatch": object([
                "name": text("The name that was found."), "in": text("windowTitle or text: where it stood."),
                "nameIsShared": flag("Whether someone else's handle had the same name, so that it does not say which of them is meant."),
            ], "Given when a person's name led to the result, not a record of the system."),
            "interaction": object([
                "title": text("What the system calls it."), "type": text("What kind of interaction it was."), "bundleID": optionalText("Its app."),
                "direction": optionalText("Whether it was sent or received."),
                "people": list(["type": "object"], "The others in it: role, handle and name."),
                "conversation": text("The conversation's identifier."), "group": text("The group's name."), "end": text("When a call ended."),
            ], "The message or call, as the system recorded it."),
        ], required: ["time"]), "The best matches first within each search. A result found by both searches appears only once."),
        "cut": text("Given when there are more results than the limit, or some did not fit in the answer, with how to see others."),
    ], required: ["results"])

    static let moment = object([
        "moment": text("The link of this moment, to keep or to give to the user."),
        "time": text("The moment's time. Each picture and text has its own time, which can be earlier."),
        "span": ["type": "object", "description": "What the link names, when it names a span."],
        "passage": object([
            "link": text("Names this text."), "text": text("The lines, in reading order."), "first": text("When it was first there."), "last": text("When it was last there."), "cut": shortened,
        ], "What the link names, when it names a passage."),
        "screens": list(object([
            "moment": text("The link of this picture."), "time": text("When this picture was taken: what it shows was on screen from then."),
            "displayID": number("The display; give it to moment_image."), "display": text("The display's name."),
            "frame": rectangle("Where the display is: x, y, width, height in points."),
            "app": text("The app of the window in front on it."), "bundleID": text("Its bundle identifier."),
            "window": text("The title of that window."), "url": text("The address of the page in it."), "cut": shortened,
            "text": ["description": "The text read in the picture, or a sentence that says why there is none.", "anyOf": [
                ["type": "string"],
                object([
                    "passages": passages, "source": source, "note": text("What holds for every text read in a picture."),
                    "reading": text("Given when the text is from an earlier reading."), "cut": cutText,
                ], required: ["passages", "source"]),
            ]],
        ], required: ["moment", "time", "displayID", "text"]), "The last picture of each display, that of the display in use first."),
        "screensNote": text("Given when no picture is held."),
        "windows": list(["type": "object"], "The windows on screen: app, bundleID, window (title), url, front, displayID, display, frame, start and end."),
        "windowText": object([
            "passages": passages, "source": source, "bundleID": optionalText("The app that gave it."),
            "start": text("From when the window held this text."), "end": optionalText("Until when; null while it still does."),
            "within": number("Start and end can be off by up to so many seconds."),
            "readUntil": text("Given when the app had more text than was read."), "cut": cutText,
        ], "The text the app in front gave of its window. It can hold what was scrolled out of sight."),
        "windowTextNote": text("Given when no text from the app is held for the window in front."),
        "states": list(["type": "object"], "The states that held: kind, start, end, within, value. One with held false was near the moment and did not hold at it."),
        "statesCut": text("Given when states near the moment did not fit in the answer: how many, and how to get them."),
        "speech": list(["type": "object"], "What was said around the moment: start, end and text."),
        "speechCut": text("Given when sentences did not fit in the answer: how many, and how to get them."),
        "sounds": list(["type": "object"], "The sounds recorded around the moment: track, start, end, and transcribed. When that is false, words can be missing from speech."),
        "events": list(["type": "object"], "Clicks, keys, typed text, copies and more around the moment: kind, time and value."),
        "eventsCut": text("Given when events did not fit in the answer: how many, and how to get them."),
        "markers": list(["type": "string"], "The times of the markers the user added around the moment."),
        "around": period,
    ], required: ["moment", "time", "screens", "windows", "states", "speech", "sounds", "events", "markers", "around"])

    static let apps = object([
        "apps": list(object([
            "app": text("The app's name."), "bundleID": text("Its bundle identifier."), "link": text("Goes to its last moment; give it to moment."),
            "last": text("When it was last in front."), "cut": shortened,
        ], required: ["app", "bundleID", "link"]), "The apps, the last used first."),
        "cut": text("Given when not all fit in the answer: how many are left, and how to get them."),
    ], required: ["apps"])

    static let people = object([
        "people": list(object([
            "name": optionalText("The person's name."), "last": text("The time of the last interaction."),
            "handles": list(object([
                "handle": text("A phone number, an address, or an app's own identifier. Give it to search."),
                "app": optionalText("The app, when the handle is its own."), "name": optionalText("The name the system last gave with it."),
                "last": text("The time of its last interaction."),
            ], required: ["handle", "last"]), "Every handle of the person."),
            "contact": object(["identifier": text("The card's identifier."), "name": optionalText("The card's name.")], "The person's contact card."),
            "cut": shortened,
        ], required: ["last", "handles"]), "The people, the last in touch first."),
        "cut": text("Given when not all fit in the answer: how many are left, and how to get them."),
    ], required: ["people"])

    static let devices = object([
        "devices": list(object([
            "identifier": text("The device's identifier."), "identifierScope": text("Where the identifier means the same device: account, thisMac or accountUntilReset."),
            "identifierMeaning": text("What the identifier is."), "hardwareIdentifier": text("The hardware identifier of a Mac."),
            "aliases": list(["type": "object"], "The identifiers Apple's sync gave the device: syncIdentifier, systemBuild, lastSync."),
            "platform": text("What system it runs."), "systemBuild": text("The build of that system."), "model": text("The device's model."), "name": text("The name the user gave it."),
            "first": text("The time of the first record held."), "last": text("The time of the last one."),
            "reportedRecords": number("How many records are held."), "apps": list(["type": "string"], "The apps used most in them."), "cut": shortened,
        ]), "This Mac and the user's other devices."),
    ], required: ["devices"])
}
