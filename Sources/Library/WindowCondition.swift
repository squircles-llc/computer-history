import Foundation

/// The windows a search is kept to: those of the apps asked for that showed a page of the
/// sites asked for. Within one kind any one of the values will do; across the two kinds
/// both must hold, as filters of different facets combine. An empty set asks for nothing of
/// its kind.
///
/// A site is known only from a window in front, whose span holds the page's address. The
/// text of a window in front (a span of kind `windowContent`) is of a site when it was read
/// while a window of the same app showing that site was in front: the window of that app
/// last put in front before the text was read, found with one step of `span_windowApplication`.
nonisolated struct WindowCondition: Sendable, Equatable {
    var bundleIDs: Set<String> = []
    /// Hosts as sites are kept (`SiteRecord.host(of:)`).
    var hosts: Set<String> = []

    var isEmpty: Bool { bundleIDs.isEmpty && hosts.isEmpty }

    /// SQLite compares the bound names byte for byte. Swift considers some
    /// spellings equal even though they produce different rows in the index.
    func hasSameBindings(as other: WindowCondition) -> Bool {
        func same(_ names: Set<String>, _ others: Set<String>) -> Bool {
            names.count == others.count && names.allSatisfy { name in
                guard let index = others.firstIndex(of: name) else { return false }
                return others[index].utf8.elementsEqual(name.utf8)
            }
        }
        return same(bundleIDs, other.bundleIDs) && same(hosts, other.hosts)
    }

    /// Sound, and what played, name the app that played it. They cannot identify a tab of that app.
    var includesSound: Bool { hosts.isEmpty }

    nonisolated struct SQL {
        let sql: String
        let bindings: [(any SQLiteBindable)?]
    }

    /// The SQL that holds for a window, its content or an app’s speech, named `span` in the
    /// statement, that is inside, with what it binds. The values are bound as JSON arrays, so
    /// that the statement is the same whatever their number; there is one parameter for each
    /// kind asked for, numbered from `firstParameter` in the order apps and sites. `1` when
    /// nothing is asked for.
    /// - Parameter bundleID: The SQL for the span's app. Only the plain one leads to the spans by
    ///   the indexes on it.
    func sql(span: String, firstParameter: Int, bundleID: ((_ span: String) -> String)? = nil) -> SQL {
        var conditions: [String] = []
        var bindings: [(any SQLiteBindable)?] = []
        if !bundleIDs.isEmpty {
            let app = bundleID?(span) ?? "json_extract(\(span).value, '$.bundleID')"
            conditions.append("\(app) IN (SELECT value FROM json_each(?\(firstParameter + bindings.count)))")
            bindings.append(Self.jsonArray(bundleIDs))
        }
        if !hosts.isEmpty {
            let hosts = "?\(firstParameter + bindings.count)"
            conditions.append(
                """
                CASE WHEN \(span).kind = 'window' THEN \(Self.hostFunction)(json_extract(\(span).value, '$.url')) IN (SELECT value FROM json_each(\(hosts)))
                ELSE EXISTS (
                    SELECT 1 FROM span AS siteWindow
                    WHERE siteWindow.id = (
                        SELECT latest.id FROM span AS latest
                        WHERE latest.kind = 'window' AND json_extract(latest.value, '$.bundleID') = json_extract(\(span).value, '$.bundleID')
                            AND json_extract(latest.value, '$.isFront') = 1 AND latest.startDate <= \(span).startDate
                        ORDER BY latest.startDate DESC LIMIT 1
                    )
                        AND (siteWindow.endDate IS NULL OR siteWindow.endDate > \(span).startDate)
                        AND \(Self.hostFunction)(json_extract(siteWindow.value, '$.url')) IN (SELECT value FROM json_each(\(hosts)))
                ) END
                """
            )
            bindings.append(Self.jsonArray(self.hosts))
        }
        let sql = conditions.isEmpty ? "1" : conditions.map { "(\($0))" }.joined(separator: " AND ")
        return SQL(sql: sql, bindings: bindings)
    }

    /// The app a span is of. What a browser's media process plays is the browser's
    /// (`NowPlayingValue.applicationBundleID`).
    static func applicationBundleID(of span: String) -> String {
        """
        CASE WHEN \(span).kind = 'nowPlaying' THEN COALESCE(json_extract(\(span).value, '$.parentBundleID'), json_extract(\(span).value, '$.bundleID'))
        ELSE json_extract(\(span).value, '$.bundleID') END
        """
    }

    /// The library's SQL function that gives the host of a page's address as sites are kept,
    /// or null for an address that is not a web page's (`SiteRecord.host(of:)`).
    static let hostFunction = "siteHost"

    private static func jsonArray(_ values: Set<String>) -> String {
        let data = try? JSONSerialization.data(withJSONObject: values.sorted())
        return data.map { String(decoding: $0, as: UTF8.self) } ?? "[]"
    }
}
