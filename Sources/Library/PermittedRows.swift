import Foundation
import SQLite3

nonisolated extension Library {
    /// The excluded apps whose records are kept from whoever asks: from an agent, for the
    /// whole of its call. `nil` for the user and for the app's own work, which read every row.
    ///
    /// It goes with the task, so each query that a call leads to has it, in whatever actor.
    /// The library's own changes and the upkeep of the indexes set it aside.
    @TaskLocal static var hiddenApps: ExcludedApps?
}

/// What an agent's statements read of the library while apps are excluded: the same tables
/// without the rows that are of an excluded app.
///
/// The text of a query is the same for the user and for an agent. For an agent the
/// definitions below go in front of it, as a `WITH` clause. In SQLite such a name stands for
/// the table of that name in the whole statement, so every choice in it, such as the latest
/// picture or the first match, is made among the permitted rows alone. SQLite says which
/// table a statement reads by which name as it compiles it. A statement of an agent that
/// reads such a table directly, or one that has no rule here, is refused.
///
/// Each row is judged by itself: a picture by what was on screen when it was taken, a text
/// by the app whose window held it, a sentence as a whole by what used sound while it was
/// said. A marker names no app.
nonisolated final class PermittedRows {
    /// Stretches of time in order and apart, each from its start up to its end, exclusive.
    struct Stretches: Equatable {
        private(set) var starts: [Double] = []
        private(set) var ends: [Double] = []

        var isEmpty: Bool { starts.isEmpty }

        /// Adds a stretch that starts no earlier than those before it.
        mutating func add(from start: Double, to end: Double) {
            guard start < end else { return }
            if let last = ends.last, start <= last {
                ends[ends.count - 1] = max(last, end)
            } else {
                starts.append(start)
                ends.append(end)
            }
        }

        /// The stretch that holds a time.
        func holding(_ time: Double) -> (start: Double, end: Double)? {
            guard let index = lastIndex(startingBefore: time.nextUp), ends[index] > time else { return nil }
            return (starts[index], ends[index])
        }

        /// Whether a stretch meets the time from `start` to `end`, both exclusive.
        func meets(from start: Double, to end: Double) -> Bool {
            lastIndex(startingBefore: end).map { ends[$0] > start } ?? false
        }

        private func lastIndex(startingBefore time: Double) -> Int? {
            var low = 0, high = starts.count
            while low < high {
                let middle = (low + high) / 2
                if starts[middle] < time { low = middle + 1 } else { high = middle }
            }
            return low > 0 ? low - 1 : nil
        }
    }

    private unowned let database: SQLiteDatabase
    /// The apps that the times were gathered for.
    private var apps: ExcludedApps?
    private var isCurrent = false
    /// When a window of an excluded app was on screen: no picture of then is given.
    private var screenTime = Stretches()
    /// The windows of excluded apps, by the rows of their spans.
    private var windows = IdentifierSet()
    /// When an excluded app used a microphone or played sound, with the full uncertainty of
    /// each end. The tracks that hold every app together can have what it said.
    private var soundTime = Stretches()
    /// Whether an app of the records is excluded, by its identifier as recorded.
    private var known: [String: Bool] = [:]
    private var statements: [String: String] = [:]
    /// How many times the times were gathered.
    private var gatherings = 0

    /// The library's connection must outlive this object.
    init(database: SQLiteDatabase) throws {
        self.database = database
        try database.define(function: "isOfExcludedApp", argumentCount: 5) { [unowned self] call in
            let names = RecordedApp.names(kind: call.text(0) ?? "", identifier: call.text(1), bundleID: call.text(2), others: [call.text(3), call.text(4)])
            call.answer(names.contains(where: isExcluded) ? 1 : 0)
        }
        try database.define(function: "isExcludedApp", argumentCount: 1) { [unowned self] call in
            call.answer(isExcluded(call.text(0)) ? 1 : 0)
        }
        try database.define(function: "screenHeldExcludedApp", argumentCount: 1) { [unowned self] call in
            call.answer(screenTime.holding(call.double(0)) == nil ? 0 : 1)
        }
        try database.define(function: "isWindowOfExcludedApp", argumentCount: 1) { [unowned self] call in
            call.answer(!call.isNull(0) && windows.contains(call.integer(0)) ? 1 : 0)
        }
        try database.define(function: "soundHeldExcludedApp", argumentCount: 2) { [unowned self] call in
            call.answer(soundTime.meets(from: call.double(0), to: call.isNull(1) ? .infinity : call.double(1)) ? 1 : 0)
        }
        try database.define(function: "beforeHiddenPictures", argumentCount: 1) { [unowned self] call in
            let time = call.double(0)
            call.answer(double: screenTime.holding(time)?.start.nextDown ?? time)
        }
        try database.define(function: "afterHiddenPictures", argumentCount: 1) { [unowned self] call in
            let time = call.double(0)
            call.answer(double: screenTime.holding(time)?.end.nextDown ?? time)
        }
        try database.define(function: "excludedTimesChanged", argumentCount: 0) { [unowned self] call in
            isCurrent = false
            call.answerNull()
        }
        for (name, rows) in [
            ("noteFrame", \.frames), ("noteSpan", \.spans), ("noteReading", \.readings), ("noteEntry", \.entries), ("notePicture", \.pictures),
        ] as [(String, WritableKeyPath<ChangedText, Set<Int64>>)] {
            try database.define(function: name, argumentCount: 1) { [unowned self] call in
                note(call.integer(0), in: rows)
                call.answerNull()
            }
        }
        let reading = { (row: String) in "json_extract(\(row).value, '$.reading')" }
        // The times of an app hardly change once it is excluded, since it is not recorded.
        let noted = { (row: String) in "\(row).kind IN (\(Self.timedKinds)) AND \(RecordedApp.sql(row))" }
        try database.execute(
            """
            CREATE TEMP TRIGGER excludedTime_insert AFTER INSERT ON main.span WHEN \(noted("NEW")) BEGIN SELECT excludedTimesChanged(); END;
            CREATE TEMP TRIGGER excludedTime_update AFTER UPDATE OF kind, startDate, endDate, resolution, identifier, value ON main.span
                WHEN (\(noted("OLD"))) OR (\(noted("NEW"))) BEGIN SELECT excludedTimesChanged(); END;
            CREATE TEMP TRIGGER deletedPeriod_insert AFTER INSERT ON main.deletedPeriod BEGIN SELECT excludedTimesChanged(); END;
            CREATE TEMP TRIGGER deletedPeriod_delete AFTER DELETE ON main.deletedPeriod BEGIN SELECT excludedTimesChanged(); END;
            CREATE TEMP TRIGGER excludedTime_delete AFTER DELETE ON main.span WHEN \(noted("OLD")) BEGIN SELECT excludedTimesChanged(); END;
            CREATE TEMP TRIGGER frameText_insert AFTER INSERT ON main.frame WHEN NEW.readingID IS NOT NULL BEGIN SELECT noteFrame(NEW.id); END;
            CREATE TEMP TRIGGER frameText_update AFTER UPDATE OF readingID, date, windowSpanID ON main.frame
                WHEN OLD.readingID IS NOT NEW.readingID OR OLD.date != NEW.date OR OLD.windowSpanID IS NOT NEW.windowSpanID
                BEGIN SELECT noteFrame(NEW.id); SELECT noteReading(OLD.readingID) WHERE OLD.readingID IS NOT NULL; END;
            CREATE TEMP TRIGGER frameText_delete AFTER DELETE ON main.frame WHEN OLD.readingID IS NOT NULL BEGIN SELECT noteReading(OLD.readingID); END;
            CREATE TEMP TRIGGER framePicture_insert AFTER INSERT ON main.framePicture BEGIN SELECT noteFrame(NEW.frameID); END;
            CREATE TEMP TRIGGER framePicture_delete AFTER DELETE ON main.framePicture BEGIN SELECT notePicture(OLD.pictureID); END;
            CREATE TEMP TRIGGER spanText_insert AFTER INSERT ON main.span WHEN \(reading("NEW")) IS NOT NULL BEGIN SELECT noteSpan(NEW.id); END;
            CREATE TEMP TRIGGER spanText_update AFTER UPDATE OF kind, startDate, endDate, identifier, value ON main.span
                WHEN \(reading("OLD")) IS NOT \(reading("NEW")) OR (OLD.kind = '\(SpanRecord.speechKind)' AND \(reading("OLD")) IS NOT NULL)
                BEGIN SELECT noteSpan(NEW.id); SELECT noteReading(\(reading("OLD"))) WHERE \(reading("OLD")) IS NOT NULL; END;
            CREATE TEMP TRIGGER spanText_delete AFTER DELETE ON main.span WHEN \(reading("OLD")) IS NOT NULL BEGIN SELECT noteReading(\(reading("OLD"))); END;
            CREATE TEMP TRIGGER passageText_delete AFTER DELETE ON main.readingPassage WHEN OLD.entryID IS NOT NULL BEGIN SELECT noteEntry(OLD.entryID); END;
            """
        )
        database.authorize(Self.allows)
    }

    private func isExcluded(_ identifier: String?) -> Bool {
        guard let apps, let identifier else { return false }
        if let answer = known[identifier] { return answer }
        let answer = apps.isExcluded(identifier)
        known[identifier] = answer
        return answer
    }

    // MARK: Definitions

    /// The kinds of span whose times hide something else than their own row.
    private static let timedKinds = "'\(SpanRecord.windowKind)', '\(AudioStateSource.inputUseKind)', '\(AudioStateSource.outputUseKind)'"

    private static func isPermitted(span row: String) -> String {
        """
        NOT \(RecordedApp.sql(mentionedIn: row)) AND NOT (\(row).kind = '\(SpanRecord.speechKind)'
            AND \(row).identifier IN ('\(SoundTrack.microphone.kind)', '\(SoundTrack.mixed.kind)') AND soundHeldExcludedApp(\(row).startDate, \(row).endDate))
        """
    }

    /// A row about a span or an event, which `spanID` or `eventID` names, goes with it.
    private static func rows(ofRecordsIn table: String) -> String {
        """
        SELECT * FROM main.\(table) AS item
        WHERE NOT EXISTS (SELECT 1 FROM main.span AS record WHERE record.id = item.spanID AND \(RecordedApp.sql("record")))
            AND NOT EXISTS (SELECT 1 FROM main.event AS record WHERE record.id = item.eventID AND \(RecordedApp.sql("record")))
        """
    }

    /// The permitted rows of each table that says of what app its rows are.
    private static let definitions: [(name: String, rows: String)] = [
        ("span", "SELECT * FROM main.span AS item WHERE \(isPermitted(span: "item"))"),
        ("event", "SELECT * FROM main.event AS item WHERE NOT \(RecordedApp.sql("item"))"),
        (
            "frame",
            "SELECT * FROM main.frame AS item WHERE NOT screenHeldExcludedApp(item.date) AND NOT isWindowOfExcludedApp(item.windowSpanID)"
        ),
        ("sound", "SELECT * FROM main.sound AS item WHERE NOT isExcludedApp(item.bundleID)"),
        ("conversation", "SELECT * FROM main.conversation AS item WHERE NOT isExcludedApp(item.app)"),
        ("interaction", rows(ofRecordsIn: "interaction")),
        ("interactionParticipant", rows(ofRecordsIn: "interactionParticipant")),
        ("importOrigin", rows(ofRecordsIn: "importOrigin")),
    ] + indexed.map { index, table in
        // A name of a `WITH` clause has no index to name, so the index is named inside.
        (name(of: index), "SELECT * FROM main.\(table) AS item INDEXED BY \(index) WHERE \(isPermitted(span: "item"))")
    }

    /// The indexes that queries name, each with its table.
    private static let indexed = ["span_reading": "span"]
    private static func name(of index: String) -> String { "by_\(index)" }

    private static let defined = Set(definitions.map(\.name))
    private static let clause = definitions.map { "\($0.name) AS NOT MATERIALIZED (\($0.rows))" }.joined(separator: ",\n")

    /// The tables that do not say of what app a row is. Texts, pictures and files are found
    /// through the rows above. `spanTime` holds only the times of spans and is always joined
    /// to them.
    private static let open: Set<String> = [
        "chunk", "deletedPeriod", "device", "deviceAlias", "entry", "entryUse", "framePicture", "importSegment", "interactionLabel", "json_each", "marker",
        "passage", "passageHash", "passageText", "passageTextBlock", "picture", "reading", "readingHash", "readingLayout", "readingLayoutBlock",
        "readingPassage", "recentEntryUse", "site", "soundFile", "soundWindow", "spanTime",
    ]

    // MARK: Statements

    /// The statement to run for one of the library's: the same for the user, and for an
    /// agent the same over the permitted rows.
    func statement(for sql: String) throws -> String {
        guard let apps = Library.hiddenApps else { return sql }
        try bringUpToDate(for: apps)
        if let statement = statements[sql] { return statement }
        var body = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        body.replace(/\b(\w+)(?:\s+AS\s+(\w+))?\s+INDEXED\s+BY\s+(\w+)/) { found in
            Self.indexed[String(found.output.3)] == nil
                ? String(found.output.0) : "\(Self.name(of: String(found.output.3))) AS \(found.output.2 ?? found.output.1)"
        }
        // A statement that the user's side compiled is kept by its text. An agent's has
        // another text also when it reads nothing, so that it is always compiled and checked.
        var statement = "/* agent */ " + body
        for (start, joint) in [("WITH RECURSIVE ", ",\n"), ("WITH ", ",\n"), ("SELECT", "\nSELECT")] where body.hasPrefix(start) {
            statement = (start == "SELECT" ? "WITH " : start) + Self.clause + joint + body.dropFirst(start.count)
            break
        }
        statements[sql] = statement
        return statement
    }

    /// Whether a step of a statement that is being compiled may be taken. An agent's may
    /// only read, and the tables of records only through their definitions.
    private static func allows(_ step: SQLiteDatabase.Step) -> Bool {
        guard Library.hiddenApps != nil else { return true }
        switch step.action {
        case SQLITE_SELECT, SQLITE_FUNCTION, SQLITE_RECURSIVE, SQLITE_TRANSACTION, SQLITE_SAVEPOINT: return true
        case SQLITE_READ:
            guard let table = step.first else { return false }
            if open.contains(table) || step.reader.map(defined.contains) == true { return true }
            // SQLite names a definition too when the statement takes none of its columns.
            // It then gives no database, and a name without one is never the table itself.
            return defined.contains(table) && step.second == "" && step.database == nil
        default:
            // The tree of times compiles statements of its own when SQLite first opens it.
            return step.first?.hasPrefix("spanTime_") == true
        }
    }

    // MARK: Text

    /// What of the text and pictures changed: the frames and spans that got some, and the
    /// readings, entries and pictures that lost a place where they were shown.
    struct ChangedText {
        var frames = Set<Int64>(), spans = Set<Int64>(), readings = Set<Int64>(), entries = Set<Int64>(), pictures = Set<Int64>()

        var count: Int { frames.count + spans.count + readings.count + entries.count + pictures.count }
    }

    /// What changed since `beginNotingText` and was not taken. `nil` when that is not known:
    /// nobody asked, a change was undone, or there is more than is worth keeping apart.
    private(set) var changedText: ChangedText?
    private static let mostChangedText = 100_000

    func beginNotingText() { changedText = ChangedText() }

    private func note(_ row: Int64, in rows: WritableKeyPath<ChangedText, Set<Int64>>) {
        guard let count = changedText?.count else { return }
        if count < Self.mostChangedText { changedText?[keyPath: rows].insert(row) } else { changedText = nil }
    }

    /// Takes at most `limit` of the rows that changed.
    func takeChangedText(atMost limit: Int) -> ChangedText {
        var taken = ChangedText()
        for rows in [\.frames, \.spans, \.readings, \.entries, \.pictures] as [WritableKeyPath<ChangedText, Set<Int64>>] {
            for row in (changedText?[keyPath: rows] ?? []).prefix(limit - taken.count) {
                taken[keyPath: rows].insert(row)
                changedText?[keyPath: rows].remove(row)
            }
        }
        return taken
    }

    // MARK: Times

    /// Gathers the times again when they are next needed: what they were
    /// read from was undone. So was some of the changed text.
    func forget() {
        isCurrent = false
        changedText = nil
    }

    /// Whether the library holds anything of the apps hidden from whoever asks.
    func hidesAnything() throws -> Bool {
        guard let apps = Library.hiddenApps else { return false }
        try bringUpToDate(for: apps)
        return !screenTime.isEmpty || !soundTime.isEmpty || known.values.contains(true)
    }

    /// What tells the permitted rows of one answer from those of another: which apps are
    /// hidden, and how many times the times were gathered.
    struct Permission: Equatable {
        let hiddenApps: ExcludedApps
        let gatherings: Int
    }

    /// `nil` for who reads every row.
    func permission() throws -> Permission? {
        guard let apps = Library.hiddenApps else { return nil }
        try bringUpToDate(for: apps)
        return Permission(hiddenApps: apps, gatherings: gatherings)
    }

    private func bringUpToDate(for apps: ExcludedApps) throws {
        guard !isCurrent || self.apps != apps else { return }
        try Library.$hiddenApps.withValue(nil) {
            if self.apps != apps {
                self.apps = apps
                known = [:]
            }
            for app in try Set(database.query(Library.recordedApplications(in: "span")) { $0.text(0) }) { _ = isExcluded(app) }
            let names = StateReading.encoded(known.filter(\.value).map(\.key).sorted())
            // Deleting old recordings takes along, up to a time, what says when an excluded app was
            // on screen or used sound. A picture or a sentence from just before it can stay, and no
            // recorded end is less certain than a checkpoint of the log, so nothing vouches for
            // those until that much later.
            let deleted = try database.query("SELECT MAX(endDate) FROM deletedPeriod") { $0.isNull(0) ? nil : $0.double(0) }.first ?? nil
            func stretches(_ condition: String, margin: String, rows: inout IdentifierSet) throws -> Stretches {
                var stretches = Stretches()
                if let deleted { stretches.add(from: -.infinity, to: deleted + ActivityRecorder.checkpointInterval) }
                _ = try database.query(
                    """
                    SELECT startDate - \(margin) AS start, endDate + \(margin), id FROM span WHERE \(condition) ORDER BY start
                    """, [names]
                ) {
                    stretches.add(from: $0.double(0), to: $0.isNull(1) ? .infinity : $0.double(1))
                    rows.insert($0.integer(2))
                }
                return stretches
            }
            let named = "json_extract(value, '$.bundleID') IN (SELECT value FROM json_each(?1))"
            windows = IdentifierSet()
            screenTime = try stretches("\(named) AND kind = '\(SpanRecord.windowKind)'", margin: "0", rows: &windows)
            // A process that names no app of its own is of the app it names by its identifier.
            var uses = IdentifierSet()
            soundTime = try stretches(
                "kind IN ('\(AudioStateSource.inputUseKind)', '\(AudioStateSource.outputUseKind)') AND (\(named) OR \(RecordedApp.sql("span")))",
                margin: "resolution", rows: &uses
            )
            gatherings += 1
            isCurrent = true
        }
    }
}
