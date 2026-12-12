import Foundation

/// The words of Settings in the language of the interface. The panes show what this gives
/// and search reads the same, so what is found is what is shown, in any language.
nonisolated struct SettingsStrings: Sendable {
    /// The language of the words, whose rules search splits and folds them by.
    let locale: Locale
    private let resolve: @Sendable (LocalizedStringResource) -> String

    init(locale: Locale, resolve: @escaping @Sendable (LocalizedStringResource) -> String) {
        self.locale = locale
        self.resolve = resolve
    }

    /// The app's string catalog, in the language the app runs in.
    static let app = SettingsStrings(locale: Locale(identifier: Bundle.main.preferredLocalizations.first ?? "en")) { String(localized: $0) }

    func callAsFunction(_ resource: LocalizedStringResource) -> String { resolve(resource) }

    /// The other words a row is found by: one entry of the catalog, the words or phrases
    /// separated by commas, written for each language by its translator.
    func words(_ resource: LocalizedStringResource) -> [String] {
        resolve(resource).split(whereSeparator: { ",，、،".contains($0) }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}
