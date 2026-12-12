import Foundation

/// The words of Settings in the language of the interface. The panes show what this gives
/// and search reads the same, so what is found is what is shown, in any language.
nonisolated struct SettingsStrings: Sendable {
    /// The language of the words, whose rules search splits and folds them by.
    let locale: Locale
    private let resolve: @Sendable (LocalizedStringResource) -> String
    private let system: @Sendable (SystemString) -> String

    /// `resolve` gives the app's own words; `system` the words taken from macOS, which have
    /// no entry of the app's in that language where the system has them.
    init(locale: Locale, system: @escaping @Sendable (SystemString) -> String = { $0.text }, resolve: @escaping @Sendable (LocalizedStringResource) -> String) {
        self.locale = locale
        self.system = system
        self.resolve = resolve
    }

    /// The app's string catalog, in the language the app runs in.
    static let app = SettingsStrings(locale: Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en")) { String(localized: $0) }

    func callAsFunction(_ resource: LocalizedStringResource) -> String { resolve(resource) }

    /// A word Settings shares with macOS, such as Cancel.
    func callAsFunction(_ word: SystemString) -> String { system(word) }

    /// The other words a row is found by: one entry of the catalog, the words or phrases
    /// separated by commas, written for each language by its translator.
    func words(_ resource: LocalizedStringResource) -> [String] {
        resolve(resource).split(whereSeparator: { ",，、،".contains($0) }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}
