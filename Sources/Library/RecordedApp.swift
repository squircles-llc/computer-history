import Foundation

/// Which fields of a span or an event name the app it is of.
///
/// The value names it as `bundleID`, and as `parentBundleID` the app that a helper plays for.
/// The identifier names an app only for the kinds of record that are about one: that of a
/// Focus, an item that plays or a message is the system's or an app's own, and can be the
/// same text as an app's identifier. A use of sound is identified by its process, which can
/// work for another app; it is of that app, and of its own only when it names no other. A
/// record that names no app is of no app.
nonisolated enum RecordedApp {
    /// The kinds whose identifier is the bundle identifier of an app.
    private static let identifiedKinds: Set<String> = [
        SpanRecord.appFocusKind, SpanRecord.exclusionKind, ActivityController.applicationLaunchedKind, ActivityController.applicationQuitKind,
    ]

    /// The kinds whose identifier is that of a process.
    private static let processKinds: Set<String> = [AudioStateSource.inputUseKind, AudioStateSource.outputUseKind]

    /// Whether a record of the kind says anything of an excluded app: it is of one, or it is a
    /// use of sound by a process of one, which worked for another app.
    static func mentionsExcluded(kind: String, identifier: String?, value: String, by excluded: ExcludedApps) -> Bool {
        processKinds.contains(kind) && excluded.isExcluded(identifier) || isExcluded(kind: kind, identifier: identifier, value: value, by: excluded)
    }

    /// Whether a record of the kind is of an excluded app, which its value names at any depth.
    static func isExcluded(kind: String, identifier: String?, value: String, by excluded: ExcludedApps) -> Bool {
        guard excluded != .none else { return false }
        if identifiedKinds.contains(kind), excluded.isExcluded(identifier) { return true }
        let json = value.contains("undleID") ? try? JSONDecoder().decode(JSONValue.self, from: Data(value.utf8)) : nil
        // A blank name is no name.
        if processKinds.contains(kind), ExcludedApps.reportedIdentifier(json?["bundleID"]?.string) == nil, excluded.isExcluded(identifier) { return true }
        guard let json else { return false }
        func holds(_ value: JSONValue) -> Bool {
            switch value {
            case .object(let object):
                ["bundleID", "parentBundleID"].contains { excluded.isExcluded(object[$0]?.string) } || object.values.contains(where: holds)
            case .array(let array): array.contains(where: holds)
            default: false
            }
        }
        return holds(json)
    }
}
