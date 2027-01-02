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
/// macOS can be slow to say what an app's counterparts are. Until it has (`isResolved`), the
/// app is left out under the identifiers known so far, and nothing else is: what is not known to
/// be of an excluded app is recorded, imported and given to agents. Only a deletion of the app's
/// recordings is not done until then.
///
/// The user names the apps to leave out. What names no app (a window whose owner cannot be
/// identified, a record without an app) is of no excluded app and is recorded.
nonisolated struct ExcludedApps: Sendable, Equatable {
    /// The identifiers of the excluded apps on every platform, in lower case.
    let identifiers: Set<String>
    /// Whether the counterparts of every one of the apps are known.
    let isResolved: Bool

    static let none = ExcludedApps(identifiers: [], isResolved: true)

    private static let catalystPrefix = "maccatalyst."

    /// - Parameter counterparts: The identifiers an installed app's bundle declares for it on
    ///   other platforms (`counterparts(of:)`), `nil` while they are not known.
    init(_ bundleIDs: Set<String>, counterparts: (String) -> [String]? = Self.counterparts(of:)) {
        var identifiers = Set<String>()
        var isResolved = true
        for bundleID in bundleIDs {
            guard let bundleID = Self.trimmedIdentifier(bundleID) else { continue }
            let declared = counterparts(bundleID)
            if declared == nil { isResolved = false }
            for identifier in [bundleID.lowercased()] + (declared ?? []).compactMap(Self.reportedIdentifier) {
                identifiers.insert(identifier)
                if identifier.hasPrefix(Self.catalystPrefix) {
                    identifiers.insert(String(identifier.dropFirst(Self.catalystPrefix.count)))
                } else {
                    identifiers.insert(Self.catalystPrefix + identifier)
                }
            }
        }
        self.identifiers = identifiers
        self.isResolved = isResolved
    }

    private init(identifiers: Set<String>, isResolved: Bool) {
        self.identifiers = identifiers
        self.isResolved = isResolved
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
    /// other platforms; none when it is not installed, `nil` while that is not known.
    static func counterparts(of bundleID: String) -> [String]? {
        AppCounterparts.shared.counterparts(of: bundleID)
    }
}
