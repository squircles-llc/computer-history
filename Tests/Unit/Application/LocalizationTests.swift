import Foundation
import Testing
@testable import App

/// The app is ready for other languages: every word it shows comes from a string catalog,
/// each with one meaning, a note for the translator and its plural forms; no literal reaches
/// the interface; and the words taken from the system come in the app's language or not at
/// all.
struct LocalizationTests {
    private static let repository = RepositoryFolder.url

    private struct Extracted: Decodable {
        struct Entry: Decodable {
            let key: String
            let comment: String?
            /// The English given in the source with `defaultValue:`, for a key that is not its English.
            let value: String?
        }

        let tables: [String: [Entry]]
    }

    /// The strings the compiler extracted from the sources of the build that made this test
    /// host: the `.stringsdata` files beside its object files.
    private static func extracted() throws -> [Extracted.Entry] {
        // …/Build/Products/<configuration>/<app>.app
        let app = Bundle.main.bundleURL
        let configuration = app.deletingLastPathComponent().lastPathComponent
        let build = app.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let objects = build.appending(path: "Intermediates.noindex/App.build/\(configuration)/App.build/Objects-normal")
        let architectures = try FileManager.default.contentsOfDirectory(at: objects, includingPropertiesForKeys: nil)
        let folder = try #require(architectures.first)
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "stringsdata" }
        #expect(files.count > 100)
        return try files.flatMap { file in
            let data = try JSONDecoder().decode(Extracted.self, from: Data(contentsOf: file))
            #expect(Set(data.tables.keys).isSubset(of: ["Localizable"]), "\(file.lastPathComponent) uses another table")
            return data.tables["Localizable"] ?? []
        }
    }

    private static func catalog(_ name: String) throws -> [String: [String: Any]] {
        let file = repository.appending(path: "Resources/\(name).xcstrings")
        let catalog = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        #expect(catalog["sourceLanguage"] as? String == "en")
        return try #require(catalog["strings"] as? [String: [String: Any]])
    }

    /// The format specifiers of a format, by type, in the order of their arguments.
    private static func specifiers(_ format: String) -> [String] {
        var found: [(position: Int, type: String)] = []
        var next = 1
        for match in format.matches(of: /%(?:(\d+)\$)?(l{0,2}[du]|@|f)/) {
            let position = match.output.1.flatMap { Int($0) } ?? next
            next += 1
            found.append((position, String(match.output.2)))
        }
        return found.sorted { $0.position < $1.position }.map(\.type)
    }

    @Test func theCatalogHoldsEveryStringOfTheSourcesWithOneMeaningAndANote() throws {
        let extracted = try Self.extracted()
        let table = try Self.catalog("Localizable")
        // One key is one meaning: a key used in two places has the same note in both.
        let comments = Dictionary(grouping: extracted, by: \.key).mapValues { Set($0.map { $0.comment ?? "" }) }
        let sourceEnglish = Dictionary(extracted.compactMap { entry in entry.value.map { (entry.key, $0) } }, uniquingKeysWith: { first, _ in first })
        for (key, notes) in comments {
            #expect(notes.count == 1, "“\(key)” has \(notes.count) notes: give each meaning its own key")
            #expect(notes.allSatisfy { !$0.isEmpty }, "“\(key)” has no note for the translator")
        }
        // The catalog is in step with the sources (Scripts/strings.sh).
        #expect(Set(table.keys) == Set(comments.keys), """
            Not in the catalog: \(Set(comments.keys).subtracting(table.keys).sorted()). \
            No longer used: \(Set(table.keys).subtracting(comments.keys).sorted())
            """)
        for (key, entry) in table {
            #expect(entry["comment"] as? String == comments[key]?.first, "“\(key)”: the catalog's note is not the source's")
            #expect(entry["extractionState"] as? String != "stale", "“\(key)” is stale")
            let english = (entry["localizations"] as? [String: Any])?["en"] as? [String: Any]
            // A key with its English in the source has that English in the catalog, so that a
            // translator, and the export, read the words the app shows.
            if let value = sourceEnglish[key] {
                #expect(english != nil, "“\(key)” has no English in the catalog: \(value)")
                if let unit = english?["stringUnit"] as? [String: Any] {
                    // The catalog numbers its placeholders (`%1$@`); the source need not.
                    let catalogValue = (unit["value"] as? String)?.replacing(/%\d+\$/, with: "%")
                    #expect(catalogValue == value, "“\(key)”: the catalog's English is not the source's, \(value)")
                }
            }
            // A count has its plural forms, in English as in every language.
            if Self.specifiers(key).contains(where: { $0.hasSuffix("d") || $0.hasSuffix("u") }) || entry["extractionState"] as? String == "extracted_with_value"
                && Self.specifiers((english?["stringUnit"] as? [String: Any])?["value"] as? String ?? "").contains(where: { $0.hasSuffix("d") }) {
                #expect(english?["variations"] != nil || english?["substitutions"] != nil, "“\(key)” counts something and has no plural forms")
            }
        }
    }

    /// The app's name is translated once, in the Info.plist's catalog; a sentence that names
    /// the app takes it as a placeholder (`LocalizedText.appName`).
    @Test func noSentenceSpellsOutTheAppsName() throws {
        for (key, entry) in try Self.catalog("Localizable") {
            let english = ((entry["localizations"] as? [String: Any])?["en"] as? [String: Any]).map { "\($0)" } ?? ""
            #expect(!key.contains("Computer History") && !english.contains("Computer History"), "“\(key)”")
        }
    }

    @Test func everyEnglishValueTakesTheArgumentsOfItsKey() throws {
        for (key, entry) in try Self.catalog("Localizable") {
            guard let english = (entry["localizations"] as? [String: Any])?["en"] as? [String: Any] else { continue }
            // A key that names a string (`menu.zoom`) has its own words as its value.
            let format = entry["extractionState"] as? String == "extracted_with_value" ? nil : key
            var values: [String] = []
            if let value = (english["stringUnit"] as? [String: Any])?["value"] as? String { values.append(value) }
            let plural = (english["variations"] as? [String: Any])?["plural"] as? [String: [String: Any]] ?? [:]
            values += plural.values.compactMap { ($0["stringUnit"] as? [String: Any])?["value"] as? String }
            for value in values where !value.contains("%#@") {
                #expect(!value.isEmpty, "“\(key)” is empty")
                if let format { #expect(Self.specifiers(value) == Self.specifiers(format), "“\(key)”: “\(value)”") }
            }
        }
    }

    /// Every translation is whole, has the plural forms its language has, and takes the
    /// English's arguments by position and type. Only the app's name may be written out in
    /// place of its placeholder, where the note allows it, and a form for one or two may say its
    /// count in words and leave out the count's placeholder, as Hebrew and Arabic do.
    @Test func everyTranslationTakesTheArgumentsOfItsEnglish() throws {
        for (key, entry) in try Self.catalog("Localizable") {
            guard let localizations = entry["localizations"] as? [String: [String: Any]], let english = localizations["en"] ?? (entry["extractionState"] as? String == "extracted_with_value" ? nil : ["stringUnit": ["value": key]]) else { continue }
            let englishFormat = ((english["variations"] as? [String: Any])?["plural"] as? [String: [String: Any]])?["other"].flatMap { ($0["stringUnit"] as? [String: Any])?["value"] as? String }
                ?? (english["stringUnit"] as? [String: Any])?["value"] as? String ?? key
            let arguments = Self.arguments(englishFormat)
            let nameMayBeWritten = (entry["comment"] as? String)?.contains("instead of the placeholder") == true
            for (language, translation) in localizations where language != "en" {
                var values: [(category: String?, value: String)] = []
                if let plural = (translation["variations"] as? [String: Any])?["plural"] as? [String: [String: Any]] {
                    let categories = Set(plural.keys)
                    let needed = Set(PluralRules.categories(of: language))
                    #expect(categories == needed, "“\(key)” in \(language) has the plural forms \(categories.sorted()), not \(needed.sorted())")
                    values = plural.compactMap { category, form in ((form["stringUnit"] as? [String: Any])?["value"] as? String).map { (category, $0) } }
                } else if let value = (translation["stringUnit"] as? [String: Any])?["value"] as? String {
                    values = [(nil, value)]
                }
                #expect(!values.isEmpty && values.allSatisfy { !$0.value.isEmpty }, "“\(key)” in \(language) is empty")
                for (category, value) in values {
                    let found = Self.arguments(value)
                    var missing = arguments.filter { found[$0.key] == nil }
                    if category == "one" || category == "two" {
                        missing = missing.filter { !["d", "ld", "lld", "u", "lu", "llu"].contains($0.value) }
                    }
                    #expect(found.allSatisfy { arguments[$0.key] == $0.value }, "“\(key)” in \(language): “\(value)”")
                    #expect(missing.isEmpty || (nameMayBeWritten && missing.values.allSatisfy { $0 == "@" }), "“\(key)” in \(language) leaves out an argument: “\(value)”")
                }
            }
        }
    }

    /// The format specifiers of a format, by the position of their argument.
    private static func arguments(_ format: String) -> [Int: String] {
        var found: [Int: String] = [:]
        var next = 1
        for match in format.matches(of: /%(?:(\d+)\$)?(l{0,2}[du]|@|f)/) {
            let position = match.output.1.flatMap { Int($0) } ?? next
            next += 1
            found[position] = String(match.output.2)
        }
        return found
    }

    /// Text that reaches the interface is never a literal: every label, title, help tag, menu
    /// item, alert, notification and accessibility text takes a value from the catalog or
    /// the system. The patterns are those of the calls that show text; a literal empty string
    /// (a control whose text is set later) is allowed.
    @Test func noLiteralReachesTheInterface() throws {
        let calls = [
            "labelWithString:", "wrappingLabelWithString:", "NSTextField(string:", "checkboxWithTitle:", "radioButtonWithTitle:",
            "NSMenuItem(title:", "NSMenu(title:", "addItem(withTitle:", "addButton(withTitle:", "NSButton(title:",
            "accessibilityDescription:", "setAccessibilityLabel(", "setAccessibilityHelp(",
            "setAccessibilityValueDescription(", "setAccessibilityTitle(",
            ".title =", ".subtitle =", ".toolTip =", "toolTip =", ".stringValue =", "stringValue =", "placeholderString =",
            "messageText =", "informativeText =", "recoverySuggestion: String? {", ".body =", "nameFieldStringValue =", "attributedTitle = NSAttributedString(string:",
        ]
        // A bare argument label stands after a call's parenthesis or comma, never after a dot
        // (`case .title:`) or as a queue's or a thread's name.
        let words = ["title:", "label:", "subtitle:"].map { #"(?<![\w.])(?<!Queue\()(?<!Executor\()(?<!Input\()(?<!Threads\()"# + NSRegularExpression.escapedPattern(for: $0) }
        let pattern = try NSRegularExpression(
            pattern: "(" + (calls.map { NSRegularExpression.escapedPattern(for: $0) } + words).joined(separator: "|") + #")\s*"[^"]"#
        )
        let sources = Self.repository.appending(path: "Sources")
        var found: [String] = []
        for case let file as URL in FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)! where file.pathExtension == "swift" {
            // The stage is in Debug builds alone, for agents.
            guard !file.path.contains("/Sources/Stage/") else { continue }
            for (number, line) in try String(contentsOf: file, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                let code = line.trimmingCharacters(in: .whitespaces)
                let text = String(line)
                guard !code.hasPrefix("//"), pattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil else { continue }
                found.append("\(file.lastPathComponent):\(number + 1): \(code)")
            }
        }
        #expect(found.isEmpty, "Literals shown in the interface:\n\(found.joined(separator: "\n"))")
    }

    /// The Info.plist's words for the system (why a permission is asked for, the copyright
    /// line) are in their catalog, with the same English.
    @Test func theInfoPlistsWordsAreInTheirCatalog() throws {
        let table = try Self.catalog("InfoPlist")
        let keys = Bundle.main.infoDictionary!.keys.filter { $0.hasSuffix("UsageDescription") }
        // The app's name takes its English from the Info.plist, which a Debug build changes:
        // its extraction state keeps the catalog's English (the export's copy) out of the build.
        let names = ["CFBundleDisplayName", "CFBundleName"]
        #expect(Set(table.keys) == Set(keys + names + ["NSHumanReadableCopyright"]))
        for name in names {
            #expect(table[name]?["shouldTranslate"] == nil, "\(name)")
            #expect(table[name]?["extractionState"] as? String == "extracted_with_value", "\(name)")
            #expect((table[name]?["comment"] as? String)?.contains("Translate it") == true, "\(name)")
        }
        for (key, entry) in table where !names.contains(key) {
            let english = (((entry["localizations"] as? [String: Any])?["en"] as? [String: Any])?["stringUnit"] as? [String: Any])?["value"] as? String
            #expect(english == Bundle.main.object(forInfoDictionaryKey: key) as? String, "\(key)")
            #expect((entry["comment"] as? String)?.isEmpty == false, "\(key)")
        }
    }

    /// The Info.plist's catalog compiles, in every language, to words and never to a key, and
    /// in English leaves the app's name to the Info.plist, which differs by configuration.
    @Test func theInfoPlistsCatalogCompilesToWords() throws {
        let output = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: output) }
        let compiler = Process()
        compiler.executableURL = URL(filePath: "/usr/bin/xcrun")
        compiler.arguments = ["xcstringstool", "compile", Self.repository.appending(path: "Resources/InfoPlist.xcstrings").path, "--output-directory", output.path]
        try compiler.run()
        compiler.waitUntilExit()
        #expect(compiler.terminationStatus == 0)
        let folders = try FileManager.default.contentsOfDirectory(at: output, includingPropertiesForKeys: nil)
        #expect(folders.contains { $0.lastPathComponent == "en.lproj" })
        for folder in folders {
            let file = folder.appending(path: "InfoPlist.strings")
            let words = try #require(NSDictionary(contentsOf: file) as? [String: String], "\(file.path)")
            for (key, value) in words {
                #expect(value != key && !value.isEmpty, "\(folder.lastPathComponent): \(key)")
            }
            if folder.lastPathComponent == "en.lproj" {
                #expect(words["CFBundleDisplayName"] == nil && words["CFBundleName"] == nil)
            }
        }
    }

    /// The built app names itself by the Info.plist's name. A Debug build, which runs the
    /// tests, carries no translation of the Info.plist's words, so that it has its own name in
    /// every language.
    @Test func theBuiltAppHasItsOwnName() throws {
        let localized = Bundle.main.localizedInfoDictionary?["CFBundleDisplayName"] as? String
        #expect((localized ?? Bundle.main.infoDictionary?["CFBundleDisplayName"] as? String) == Bundle.main.infoDictionary?["CFBundleDisplayName"] as? String)
        #expect(LocalizedText.appName == Bundle.main.infoDictionary?["CFBundleDisplayName"] as? String)
        let resources = try #require(Bundle.main.resourceURL)
        let folders = try FileManager.default.contentsOfDirectory(at: resources, includingPropertiesForKeys: nil).filter { $0.pathExtension == "lproj" }
        #expect(!folders.isEmpty)
        for folder in folders {
            let file = folder.appending(path: "InfoPlist.strings")
            #expect(!FileManager.default.fileExists(atPath: file.path), "\(folder.lastPathComponent) translates the Info.plist in a Debug build")
        }
    }

    /// Every word taken from the system is where it was found, in English the app's own.
    @Test(arguments: SystemString.allCases) func aSystemStringIsWhereItWasFound(_ string: SystemString) throws {
        let english = try #require(SystemString.lookUp(string.source, language: "en"), "\(string.source.description)")
        #expect(english == string.fallback)
        #expect(SystemString.isPresent(string.source))
        // The system has German, Hebrew and Simplified Chinese for each, and translates each
        // but the words it keeps in English in that language.
        for language in ["de", "he", "zh-Hans"] {
            let value = try #require(SystemString.lookUp(string.source, language: language), "\(string.source.description) in \(language)")
            // "OK" and "Space" are the same word in some languages and not in others.
            if ["OK", "Space"].contains(english) { continue }
            if Self.keptInEnglish[language, default: []].contains(english) {
                #expect(value.trimmingCharacters(in: .whitespaces.union(CharacterSet(charactersIn: "\u{200E}\u{200F}"))) == english)
                continue
            }
            #expect(value != english, "\(string.source.description) in \(language) is the English")
        }
    }

    /// The app's own entry of each word taken from the system is the system's word in every
    /// language the system has, so that a word the system renames or translates anew fails
    /// here rather than leave the app's copy behind.
    @Test(arguments: SystemString.allCases) func aSystemStringsEntryIsTheSystemsWordInEveryLanguage(_ string: SystemString) throws {
        let languages = Bundle.main.localizations.filter { $0 != "Base" }
        #expect(languages.count > 40)
        for language in languages {
            guard let system = SystemString.lookUp(string.source, language: language) else { continue }
            var resource = string.fallbackResource
            resource.locale = Locale(identifier: language)
            #expect(String(localized: resource) == system, "\(string.source.description) in \(language)")
        }
    }

    /// "Low Data Mode" has no string of the system's in the sense the app's sentences use it,
    /// so each translation holds the name System Settings, Network, gives the switch, as it is
    /// written there; a rename fails here.
    @Test func lowDataModeIsNamedAsSystemSettingsNamesIt() throws {
        let name = SystemString.Source.path("/System/Library/ExtensionKit/Extensions/Network.appex", "Localizable", "TETHERED_ETHERNET_LOW_DATA_MODE")
        let table = try Self.catalog("Localizable")
        let sentences = ["Paused for Low Data Mode.", "The download is paused while in Low Data Mode to reduce network data usage."]
        func folded(_ text: String) -> String { text.replacingOccurrences(of: "\u{AD}", with: "").lowercased() }
        var checked = 0
        for language in Bundle.main.localizations where language != "Base" {
            let system = try #require(SystemString.lookUp(name, language: language), "\(language)")
            for sentence in sentences {
                let localizations = try #require(table[sentence]?["localizations"] as? [String: [String: [String: String]]])
                let translation = localizations[language]?["stringUnit"]?["value"] ?? sentence
                #expect(folded(translation).contains(folded(system)), "“\(sentence)” in \(language) does not say “\(system)”")
                checked += 1
            }
        }
        #expect(checked > 80)
    }

    /// The words the system keeps in English in a language, such as a key's name on a
    /// Simplified Chinese keyboard.
    private static let keptInEnglish: [String: Set<String>] = [
        "de": ["Fitness", "Dock"],
        "he": ["Shift"],
        "zh-Hans": ["Control", "Option", "Shift", "Command"],
    ]

    /// A Focus is named by the system's name for its kind, and one whose name macOS does not
    /// give is not named by its kind.
    @Test func aFocusIsNamedAsTheSystemNamesIt() {
        for kind in BiomeStream.focusSemanticTypes where !["Unknown", "Custom"].contains(kind) {
            #expect(SystemString.focus(ofKind: kind) != nil, "\(kind)")
        }
        #expect(SystemString.focus(ofKind: "Custom") == nil && SystemString.focus(ofKind: "Unknown") == nil)
        #expect(SystemString.focus(ofKind: "Reading")?.text == "Reading")
        #expect(SystemString.lookUp(SystemString.readingFocus.source, language: "de") == "Lesen")
        #expect(SystemString.lookUp(SystemString.focus.source, language: "de") == "Fokus")
    }

    @Test func aLanguageTheSystemLacksIsNotTakenFromItsEnglish() {
        // AppKit has no Irish, nor Welsh: the bundle's answer would be its own English.
        for language in ["ga", "cy"] { #expect(SystemString.lookUp(SystemString.cancel.source, language: language) == nil) }
        #expect(SystemString.lookUp(SystemString.Source.appKit("Common", "No Such Key"), language: "en") == nil)
        #expect(SystemString.lookUp(SystemString.Source(location: .path("/No/Such/Bundle"), table: "Common", key: "Cancel"), language: "en") == nil)
    }

    @Test func aRegionOrAnAliasOfALanguageFindsIt() {
        #expect(SystemString.lookUp(SystemString.cancel.source, language: "fr-CA") == "Annuler")
        #expect(SystemString.lookUp(SystemString.cancel.source, language: "de-AT") == "Abbrechen")
        #expect(SystemString.lookUp(SystemString.cancel.source, language: "nb") == "Avbryt")
        #expect(SystemString.isSameLanguage("no", "nb"))
        #expect(SystemString.isSameLanguage("zh_CN", "zh-Hans"))
        #expect(!SystemString.isSameLanguage("zh_TW", "zh-Hans"))
        #expect(SystemString.isSameLanguage("zh_HK", "zh-HK"))
        #expect(!SystemString.isSameLanguage("en", "sr"))
        #expect(!SystemString.isSameLanguage("sr-Latn", "sr-Cyrl"))
    }

    /// A string equal to its key is a translation, not a missing one.
    @Test func aStringEqualToItsKeyIsTaken() {
        #expect(SystemString.lookUp(SystemString.Source.appKit("Common", "Show All"), language: "en") == "Show All")
    }
}
