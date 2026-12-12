import AppKit

/// The apps the user excluded, as records of other devices name them.
///
/// One app can have another bundle identifier on another platform, and records differ in
/// letter case. An excluded app is matched in any letter case, under its own identifier and
/// under the identifiers the system says are the same app: those its bundle declares as its
/// counterparts on other platforms (`LSCounterpartIdentifiers`), and the iPad app's
/// identifier of a Mac Catalyst app, which is the Mac app's without its `maccatalyst.`
/// prefix. An app whose other versions have identifiers of their own, with nothing that
/// joins them, is excluded on each platform by choosing that version.
///
/// A record that names no app could be of an excluded app, so while any app is excluded it
/// is not taken for one that is not (`isExcluded(_:)`).
nonisolated struct ExcludedApps: Sendable, Equatable {
    /// The identifiers of the excluded apps on every platform, in lower case.
    let identifiers: Set<String>

    static let none = ExcludedApps(identifiers: [])

    private static let catalystPrefix = "maccatalyst."

    /// - Parameter counterparts: The identifiers an installed app's bundle declares for it on
    ///   other platforms (`counterparts(of:)`).
    init(_ bundleIDs: Set<String>, counterparts: (String) -> [String] = Self.counterparts(of:)) {
        var identifiers = Set<String>()
        for bundleID in bundleIDs {
            for identifier in [bundleID] + counterparts(bundleID) {
                let identifier = identifier.lowercased()
                identifiers.insert(identifier)
                if identifier.hasPrefix(Self.catalystPrefix) {
                    identifiers.insert(String(identifier.dropFirst(Self.catalystPrefix.count)))
                } else {
                    identifiers.insert(Self.catalystPrefix + identifier)
                }
            }
        }
        self.identifiers = identifiers
    }

    private init(identifiers: Set<String>) {
        self.identifiers = identifiers
    }

    /// Whether a record of the app `bundleID` is left out: of an excluded app, or of no app
    /// named while any is excluded.
    func isExcluded(_ bundleID: String?) -> Bool {
        guard !identifiers.isEmpty else { return false }
        guard let bundleID, !bundleID.isEmpty else { return true }
        return identifiers.contains(bundleID.lowercased())
    }

    /// The identifiers that the bundle of the app installed on this Mac declares for it on
    /// other platforms; none when it is not installed.
    static func counterparts(of bundleID: String) -> [String] {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return [] }
        return Bundle(url: url)?.object(forInfoDictionaryKey: "LSCounterpartIdentifiers") as? [String] ?? []
    }
}
