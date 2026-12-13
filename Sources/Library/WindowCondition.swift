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

    /// A caller that cannot show records of excluded apps applies this before choosing
    /// which occurrence of a reading to show. The nearest frame may belong to another app.
    var excluded = ExcludedApps.none

    var isEmpty: Bool { bundleIDs.isEmpty && hosts.isEmpty && excluded.identifiers.isEmpty }

    /// SQLite compares the bound names byte for byte. Swift considers some
    /// spellings equal even though they produce different rows in the index.
    func hasSameBindings(as other: WindowCondition) -> Bool {
        func same(_ names: Set<String>, _ others: Set<String>) -> Bool {
            names.count == others.count && names.allSatisfy { name in
                guard let index = others.firstIndex(of: name) else { return false }
                return others[index].utf8.elementsEqual(name.utf8)
            }
        }
        return same(bundleIDs, other.bundleIDs) && same(hosts, other.hosts) && same(excluded.identifiers, other.excluded.identifiers)
    }

    /// Sound names the app that played it. It cannot identify a tab of that app.
    var includesSpeech: Bool { hosts.isEmpty }

    /// The span and the screen can be tested together or in separate queries
    /// that share the same bindings, when a subquery chooses the frame.
    nonisolated struct SQL {
        let span: String
        let blockedSince: String?
        /// Whether an excluded window was visible for as long as the span lasted,
        /// which leaves none of the span's frames to test one by one.
        let blockedThroughout: String?
        let bindings: [(any SQLiteBindable)?]

        var screen: String? { blockedSince.map { "\($0) IS NULL" } }
        var sql: String { screen.map { "\(span) AND \($0)" } ?? span }
    }

    /// The SQL that holds for a window, its content or an app’s speech, named `span` in the
    /// statement, that is inside, with what it binds. The values are bound as JSON arrays, so
    /// that the statement is the same whatever their number; there is one parameter for each
    /// kind asked for, numbered from `firstParameter` in the order apps, exclusions and sites. `1` when
    /// nothing is asked for. For a recorded screen, pass its date to test the other
    /// visible windows as well as the one in front.
    func sql(span: String, firstParameter: Int, screenAt date: String? = nil) -> SQL {
        var conditions: [String] = []
        var bindings: [(any SQLiteBindable)?] = []
        var blockedSince: String?
        var blockedThroughout: String?
        if !bundleIDs.isEmpty {
            conditions.append("json_extract(\(span).value, '$.bundleID') IN (SELECT value FROM json_each(?\(firstParameter + bindings.count)))")
            bindings.append(Self.jsonArray(bundleIDs))
        }
        if !excluded.identifiers.isEmpty {
            let apps = firstParameter + bindings.count
            // A Now Playing reading can name both a helper and the app it plays for.
            for key in ["bundleID", "parentBundleID"] {
                conditions.append("lower(COALESCE(json_extract(\(span).value, '$.\(key)'), '')) NOT IN (SELECT value FROM json_each(?\(apps)))")
            }
            if let date {
                blockedSince = Self.excludedWindow(from: date, to: date, apps: apps)
            }
            blockedThroughout = Self.excludedWindow(throughout: span, apps: apps)
            bindings.append(Self.jsonArray(excluded.identifiers))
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
        return SQL(span: sql, blockedSince: blockedSince, blockedThroughout: blockedThroughout, bindings: bindings)
    }

    enum Boundary { case start, end }

    /// The earliest start or latest end of an excluded window visible during
    /// the given interval, including windows behind the one in front. The time
    /// tree narrows the rows before reading any bundle identifiers.
    static func excludedWindow(from start: String, to end: String, apps: Int, boundary: Boundary = .start) -> String {
        let edge = boundary == .start ? "MIN(visible.startDate)" : "MAX(COALESCE(visible.endDate, \(Library.openSpanEnd)))"
        return """
        (SELECT \(edge) FROM spanTime AS edge CROSS JOIN span AS visible ON visible.id = edge.id
         WHERE edge.startDate <= \(end) AND edge.endDate >= \(start) AND visible.kind = 'window'
            AND visible.startDate <= \(end) AND (visible.endDate IS NULL OR visible.endDate > \(start))
            AND lower(json_extract(visible.value, '$.bundleID')) IN (SELECT value FROM json_each(?\(apps))))
        """
    }

    /// Whether one excluded window was visible from the start of the span named `span` until
    /// after its end, so at every date inside it. The time tree keeps an open span's end
    /// beyond any date, so only an excluded window that is still open covers an open span.
    static func excludedWindow(throughout span: String, apps: Int) -> String {
        """
        EXISTS (SELECT 1 FROM spanTime AS edge CROSS JOIN span AS visible ON visible.id = edge.id
         WHERE edge.startDate <= \(span).startDate AND edge.endDate >= COALESCE(\(span).endDate, 1e38) AND visible.kind = 'window'
            AND visible.startDate <= \(span).startDate
            AND (visible.endDate IS NULL OR (\(span).endDate IS NOT NULL AND visible.endDate > \(span).endDate))
            AND lower(json_extract(visible.value, '$.bundleID')) IN (SELECT value FROM json_each(?\(apps))))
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
