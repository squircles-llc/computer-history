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

    /// What names the app of a record of the kind, among its identifier, the app its value
    /// names and the other apps there.
    static func names(kind: String, identifier: String?, bundleID: String?, others: [String?]) -> [String] {
        var names = ([bundleID] + others).compactMap(\.self)
        // A blank name is no name.
        let isNamed = !processKinds.contains(kind) || ExcludedApps.reportedIdentifier(bundleID) != nil
        if let identifier, identifiedKinds.contains(kind) || !isNamed { names.append(identifier) }
        return names
    }

    /// The SQL that holds when `row`, a span or an event, is of an excluded app. It reads
    /// the fields that the app writes. An element that was clicked names its own app.
    static func sql(_ row: String, function: String = "isOfExcludedApp") -> String {
        "\(function)(\(fields(row)))"
    }

    /// The fields of `row` that name apps, as the arguments of a function that judges them
    /// (`names(kind:identifier:bundleID:others:)`): its kind, identifier, app and other apps.
    static func fields(_ row: String) -> String {
        let fields = ["bundleID", "parentBundleID", "target.bundleID"].map { "json_extract(\(row).value, '$.\($0)')" }
        return "\(row).kind, \(row).identifier, \(fields.joined(separator: ", "))"
    }

    /// The SQL that holds when `row`, a span, says anything of an excluded app (`mentionsExcluded`).
    static func sql(mentionedIn row: String) -> String {
        let kinds = processKinds.sorted().map { "'\($0)'" }.joined(separator: ", ")
        return "(\(sql(row)) OR \(row).kind IN (\(kinds)) AND isExcludedApp(\(row).identifier))"
    }

    /// Whether a span is there only because an app was excluded, and so says when one was at
    /// work: that a microphone was not recorded while one used it, or that an app is excluded.
    static func tellsOfExclusion(kind: String, value: String) -> Bool {
        if kind == SpanRecord.exclusionKind { return true }
        guard kind == SpanRecord.unavailableKind, let value = try? JSONDecoder().decode(JSONValue.self, from: Data(value.utf8)) else { return false }
        return value["reason"]?.string == SoundStateSource.excludedAppReason
    }

    /// The SQL that holds when `row`, a span, is there only because an app was excluded.
    static func sql(tellingOfExclusion row: String) -> String {
        """
        (\(row).kind = '\(SpanRecord.exclusionKind)' OR (\(row).kind = '\(SpanRecord.unavailableKind)'
            AND json_extract(\(row).value, '$.reason') IS '\(SoundStateSource.excludedAppReason)'))
        """
    }

    /// Whether a record of the kind says anything of an excluded app: it is of one, or it is a
    /// use of sound by a process of one, which worked for another app.
    static func mentionsExcluded(kind: String, identifier: String?, value: String, by excluded: ExcludedApps) -> Bool {
        processKinds.contains(kind) && excluded.isExcluded(identifier) || isExcluded(kind: kind, identifier: identifier, value: value, by: excluded)
    }

    /// Whether a record of the kind is of an excluded app, which its value names at any depth.
    static func isExcluded(kind: String, identifier: String?, value: String, by excluded: ExcludedApps) -> Bool {
        guard excluded != .none else { return false }
        let json = value.contains("undleID") ? try? JSONDecoder().decode(JSONValue.self, from: Data(value.utf8)) : nil
        func held(in value: JSONValue) -> [String?] {
            switch value {
            case .object(let object): ["bundleID", "parentBundleID"].map { object[$0]?.string } + object.values.flatMap(held)
            case .array(let array): array.flatMap(held)
            default: []
            }
        }
        return names(kind: kind, identifier: identifier, bundleID: json?["bundleID"]?.string, others: json.map(held) ?? []).contains(where: excluded.isExcluded)
    }
}
