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
/// The user names the apps to leave out. What names no app (a window whose owner cannot be
/// identified, a record without an app) is of no excluded app and is recorded.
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
            guard let bundleID = Self.trimmedIdentifier(bundleID) else { continue }
            for identifier in [bundleID.lowercased()] + counterparts(bundleID).compactMap(Self.reportedIdentifier) {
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

    /// Whether `bundleID` names an excluded app. No app named is not an excluded app.
    func isExcluded(_ bundleID: String?) -> Bool {
        Self.reportedIdentifier(bundleID).map(identifiers.contains) ?? false
    }

    /// Capture, import and retrieval compare the same spelling without changing
    /// the source record or the case used to look up an installed app.
    static func reportedIdentifier(_ bundleID: String?) -> String? {
        trimmedIdentifier(bundleID)?.lowercased()
    }

    /// An identifier as the library stores it: without white space around it, `nil` when
    /// nothing is left. The library's queries compare stored identifiers in lower case only,
    /// so an identifier read from outside is stored in this form.
    static func storedIdentifier(_ bundleID: String?) -> String? {
        trimmedIdentifier(bundleID)
    }

    private static func trimmedIdentifier(_ bundleID: String?) -> String? {
        guard let app = bundleID?.trimmingCharacters(in: .whitespacesAndNewlines), !app.isEmpty else { return nil }
        return app
    }

    /// The identifiers that the bundle of the app installed on this Mac declares for it on
    /// other platforms; none when it is not installed.
    /// The bundle can be on a volume that waits for the user's answer, and this is asked as
    /// capture starts: an app that does not answer in time is taken without counterparts.
    static func counterparts(of bundleID: String) -> [String] {
        SystemCallThreads.bundleReads.runWaiting("counterparts \(bundleID)", group: bundleID.lowercased()) {
            guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return [String]() }
            return Bundle(url: url)?.object(forInfoDictionaryKey: "LSCounterpartIdentifiers") as? [String] ?? []
        } ?? []
    }
}
