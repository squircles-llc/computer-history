import Foundation

/// The ways the interface puts texts together, each decided for every language by the string
/// catalog: quotation marks, facts side by side, and how many more there are.
nonisolated enum LocalizedText {
    /// The app's name as the Finder and the Dock show it, in the language the app runs in.
    static var appName: String {
        (Bundle.main.localizedInfoDictionary?["CFBundleDisplayName"] ?? Bundle.main.infoDictionary?["CFBundleDisplayName"]) as? String ?? ProcessInfo.processInfo.processName
    }

    /// The name of the state the user puts recording in by turning it off, as a title: the
    /// menu's status line, Audio's subtitle, the timeline's line at Now and the pause reminder's
    /// title. The moment's info says it in its own sentence case ("Recording paused").
    static var recordingPaused: String {
        String(localized: "Recording Paused", comment: "The name of the state the user puts recording in by pausing it, as a title: the status under the app's name in its menu, under Audio while Audio is on, the timeline's line at Now, and the title of the notification and of the alert that remind the user of a pause.")
    }

    /// A text quoted, in the quotation marks of the language.
    static func quoted(_ text: String) -> String {
        String(localized: "“\(text)”", comment: "A text that was said, typed, copied or selected, quoted. Use the quotation marks of your language.")
    }

    /// Facts about one thing side by side, as "macOS 27.3 · Dark appearance".
    static func facts(_ items: [String]) -> String {
        guard var text = items.first else { return "" }
        for item in items.dropFirst() {
            text = String(
                localized: "\(text) · \(item)",
                comment: "Two facts about one thing side by side, such as a time and where it was reported: “2:14:05 PM · Reported by macOS”. The first may itself be facts side by side."
            )
        }
        return text
    }

    /// Sentences one after the other, as a paragraph.
    static func sentences(_ items: [String]) -> String {
        guard var text = items.first else { return "" }
        for item in items.dropFirst() {
            text = String(localized: "\(text) \(item)", comment: "Two sentences one after the other in one paragraph. The first may itself be several sentences. Leave out the space if your language puts none between sentences.")
        }
        return text
    }

    /// Key symbols kept in their order, left to right, inside text of any direction: in a
    /// sentence written from right to left, "⌘↩" would otherwise be shown as "↩⌘".
    static func keys(_ symbols: String) -> String {
        "\u{2066}\(symbols)\u{2069}"
    }

    /// Names one after the other, without a conjunction, for names that may themselves hold
    /// one: "Input and Window Text, Sound".
    static func names(_ items: [String]) -> String {
        guard var text = items.first else { return "" }
        for item in items.dropFirst() {
            text = String(localized: "\(text), \(item)", comment: "Names one after the other in a short list without “and”, such as the kinds of recording missing at a moment: “Input and Window Text, Sound”. The first may itself be names one after the other.")
        }
        return text
    }

    /// The first items of a list, and how many more there are: "Safari, Mail and 3 more".
    static func someOf(_ items: [String], shown: Int) -> String {
        guard items.count > shown + 1 else { return items.formatted(.list(type: .and)) }
        let more = String(localized: "\(items.count - shown) more", comment: "The last item of a list that shows only its first items: how many items are not shown.")
        return (items.prefix(shown) + [more]).formatted(.list(type: .and))
    }
}
