import Foundation
import SQLite3
import Synchronization

nonisolated extension Library {
    /// The excluded apps whose records are kept from whoever asks: from an agent, for the
    /// whole of its call. `nil` for the user and for the app's own work, which read every row
    /// and write. An agent for whom no app is excluded has an empty set, and only reads.
    ///
    /// It goes with the task, so each query that a call leads to has it, in whatever actor.
    /// The library's own changes and the upkeep of the indexes set it aside.
    @TaskLocal static var hiddenApps: ExcludedApps?
}

/// What an agent's statements read of the library: the same tables without the rows that are
/// of an excluded app or that say when one was left out (`RecordedApp.tellsOfExclusion`).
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

    /// Who is hidden, and when that hides something else than their own rows: what one answer
    /// is permitted. It is never changed. Another takes its place once it is whole, so what
    /// was gathered for other apps, or of which a part could not be read, is never gone by.
    final class Permission {
        let apps: ExcludedApps
        /// When a statement or a part of the gathering last used it.
        fileprivate var lastUse = ContinuousClock.now
        /// When a window of an excluded app was on screen: no picture of then is given.
        fileprivate(set) var screenTime = Stretches()
        /// The windows of excluded apps, by the rows of their spans.
        fileprivate(set) var windows = IdentifierSet()
        /// When an excluded app used a microphone or played sound, with the full uncertainty of
        /// each end. The tracks that hold every app together can have what it said.
        fileprivate(set) var soundTime = Stretches()
        /// Whether an app of the records is excluded, by its identifier as recorded. The
        /// answers depend on the apps alone.
        private var known: [String: Bool] = [:]

        fileprivate init(apps: ExcludedApps) { self.apps = apps }

        fileprivate func isExcluded(_ identifier: String?) -> Bool {
            guard let identifier, apps != .none else { return false }
            if let answer = known[identifier] { return answer }
            let answer = apps.isExcluded(identifier)
            known[identifier] = answer
            return answer
        }
    }

    private unowned let database: SQLiteDatabase
    /// Counts the changes after which an answer may hold what may not be given any more.
    private let revision: AnswerRevision
    /// What the statement being run is permitted, of those in `kept`; `nil` when nothing is.
    private var gathered: Permission?
    /// What was gathered for the lists used last, the one used last at the end (`makeRoom()`):
    /// around a change of the list, calls for the old one and for the new ones do not gather in
    /// turn.
    private var kept: [Permission] = []
    private var statements: [String: String] = [:]

    /// The library's connection must outlive this object.
    init(database: SQLiteDatabase, revision: AnswerRevision) throws {
        self.database = database
        self.revision = revision
        try database.define(function: "isOfExcludedApp", argumentCount: 5) { [unowned self] call in
            let names = RecordedApp.names(kind: call.text(0) ?? "", identifier: call.text(1), bundleID: call.text(2), others: [call.text(3), call.text(4)])
            call.answer(names.contains(where: isExcluded) ? 1 : 0)
        }
        // A record of an app changed: the times of each list that excludes the app, gathered or
        // being gathered, are gathered again, also when the change falls between two parts.
        try database.define(function: "timesOfRecordChanged", argumentCount: 5) { [unowned self] call in
            guard !kept.isEmpty || !pendings.isEmpty else { return call.answerNull() }
            let names = RecordedApp.names(kind: call.text(0) ?? "", identifier: call.text(1), bundleID: call.text(2), others: [call.text(3), call.text(4)])
            forgetTimes { permission in names.contains(where: permission.isExcluded) }
            call.answerNull()
        }
        try database.define(function: "isExcludedApp", argumentCount: 1) { [unowned self] call in
            call.answer(isExcluded(call.text(0)) ? 1 : 0)
        }
        try database.define(function: "screenHeldExcludedApp", argumentCount: 1) { [unowned self] call in
            call.answer(gathered?.screenTime.holding(call.double(0)) == nil ? 0 : 1)
        }
        try database.define(function: "isWindowOfExcludedApp", argumentCount: 1) { [unowned self] call in
            call.answer(!call.isNull(0) && gathered?.windows.contains(call.integer(0)) == true ? 1 : 0)
        }
        try database.define(function: "soundHeldExcludedApp", argumentCount: 2) { [unowned self] call in
            call.answer(gathered?.soundTime.meets(from: call.double(0), to: call.isNull(1) ? .infinity : call.double(1)) == true ? 1 : 0)
        }
        try database.define(function: "beforeHiddenPictures", argumentCount: 1) { [unowned self] call in
            let time = call.double(0)
            call.answer(double: gathered?.screenTime.holding(time)?.start.nextDown ?? time)
        }
        try database.define(function: "afterHiddenPictures", argumentCount: 1) { [unowned self] call in
            let time = call.double(0)
            call.answer(double: gathered?.screenTime.holding(time)?.end.nextDown ?? time)
        }
        try database.define(function: "excludedTimesChanged", argumentCount: 0) { [unowned self] call in
            forgetTimes()
            call.answerNull()
        }
        // Told of each write that can hide what an answer already holds, whoever asked last.
        try database.define(function: "mayHideOfApps", argumentCount: 4) { [unowned self] call in
            self.revision.note(apps: (0..<4).compactMap { call.text($0) })
            call.answerNull()
        }
        // The same, for a record by the apps it is of (`RecordedApp.names`): a process that
        // works for another app is of that one.
        try database.define(function: "mayHideOfRecord", argumentCount: 5) { [unowned self] call in
            self.revision.note(apps: RecordedApp.names(kind: call.text(0) ?? "", identifier: call.text(1), bundleID: call.text(2), others: [call.text(3), call.text(4)]))
            call.answerNull()
        }
        try database.define(function: "mayHideAnything", argumentCount: 0) { [unowned self] call in
            self.revision.advance()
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
        let timed = { (row: String) in "\(row).kind IN (\(Self.timedKinds))" }
        let noted = { (row: String) in "SELECT \(RecordedApp.sql(row, function: "timesOfRecordChanged")) WHERE \(timed(row));" }
        try database.execute(
            """
            CREATE TEMP TRIGGER excludedTime_insert AFTER INSERT ON main.span WHEN \(timed("NEW")) BEGIN \(noted("NEW")) END;
            CREATE TEMP TRIGGER excludedTime_update AFTER UPDATE OF kind, startDate, endDate, resolution, identifier, value ON main.span
                WHEN \(timed("OLD")) OR \(timed("NEW")) BEGIN \(noted("OLD")) \(noted("NEW")) END;
            CREATE TEMP TRIGGER deletedPeriod_insert AFTER INSERT ON main.deletedPeriod BEGIN SELECT excludedTimesChanged(); END;
            CREATE TEMP TRIGGER deletedPeriod_delete AFTER DELETE ON main.deletedPeriod BEGIN SELECT excludedTimesChanged(); END;
            CREATE TEMP TRIGGER excludedTime_delete AFTER DELETE ON main.span WHEN \(timed("OLD")) BEGIN \(noted("OLD")) END;
            CREATE TEMP TRIGGER frameText_insert AFTER INSERT ON main.frame WHEN NEW.readingID IS NOT NULL BEGIN SELECT noteFrame(NEW.id); END;
            CREATE TEMP TRIGGER frameText_update AFTER UPDATE OF readingID, date, windowSpanID ON main.frame
                WHEN OLD.readingID IS NOT NEW.readingID OR OLD.date != NEW.date OR OLD.windowSpanID IS NOT NEW.windowSpanID
                BEGIN SELECT noteFrame(NEW.id); SELECT noteReading(OLD.readingID) WHERE OLD.readingID IS NOT NULL; END;
            CREATE TEMP TRIGGER frameText_delete AFTER DELETE ON main.frame WHEN OLD.readingID IS NOT NULL BEGIN SELECT noteReading(OLD.readingID); END;
            CREATE TEMP TRIGGER framePicture_insert AFTER INSERT ON main.framePicture BEGIN SELECT noteFrame(NEW.frameID); END;
            CREATE TEMP TRIGGER framePicture_delete AFTER DELETE ON main.framePicture BEGIN SELECT notePicture(OLD.pictureID); END;
            CREATE TEMP TRIGGER spanText_insert AFTER INSERT ON main.span WHEN \(reading("NEW")) IS NOT NULL BEGIN SELECT noteSpan(NEW.id); END;
            CREATE TEMP TRIGGER spanText_update AFTER UPDATE OF kind, startDate, endDate, identifier, value ON main.span
                WHEN \(reading("OLD")) IS NOT \(reading("NEW")) OR (\(reading("OLD")) IS NOT NULL AND (OLD.kind = '\(SpanRecord.speechKind)'
                    OR OLD.kind != NEW.kind OR OLD.identifier IS NOT NEW.identifier OR OLD.value IS NOT NEW.value OR OLD.startDate != NEW.startDate))
                BEGIN SELECT noteSpan(NEW.id); SELECT noteReading(\(reading("OLD"))) WHERE \(reading("OLD")) IS NOT NULL; END;
            CREATE TEMP TRIGGER spanText_delete AFTER DELETE ON main.span WHEN \(reading("OLD")) IS NOT NULL BEGIN SELECT noteReading(\(reading("OLD"))); END;
            CREATE TEMP TRIGGER passageText_delete AFTER DELETE ON main.readingPassage WHEN OLD.entryID IS NOT NULL BEGIN SELECT noteEntry(OLD.entryID); END;
            """
        )
        // What can make an answer hold what may not be given any more, for any list of excluded
        // apps: a record that is changed or deleted, a time of an app's window or sound that is
        // recorded or changed, a picture that is moved, a sentence or a marker that goes. A record
        // that is only added hides nothing that was given before it.
        try database.execute(
            """
            CREATE TEMP TRIGGER answer_timeAdded AFTER INSERT ON main.span WHEN NEW.kind IN (\(Self.timedKinds)) BEGIN SELECT mayHideOfRecord(\(RecordedApp.fields("NEW"))); END;
            CREATE TEMP TRIGGER answer_spanChanged AFTER UPDATE OF kind, identifier, value, startDate, endDate, resolution ON main.span BEGIN
                SELECT mayHideAnything() WHERE OLD.kind = '\(SpanRecord.speechKind)' OR NEW.kind != OLD.kind
                    OR (\(RecordedApp.sql(tellingOfExclusion: "NEW")) AND NOT \(RecordedApp.sql(tellingOfExclusion: "OLD")));
                SELECT mayHideOfRecord(\(RecordedApp.fields("NEW"))); SELECT mayHideOfRecord(\(RecordedApp.fields("OLD"))) WHERE OLD.kind IN (\(Self.timedKinds));
                SELECT mayHideOfApps(NEW.identifier, NULL, NULL, NULL) WHERE NEW.kind IN (\(Self.useKinds)) AND NEW.identifier IS NOT OLD.identifier;
            END;
            CREATE TEMP TRIGGER answer_spanDeleted AFTER DELETE ON main.span BEGIN SELECT mayHideAnything(); END;
            CREATE TEMP TRIGGER answer_eventChanged AFTER UPDATE OF kind, identifier, value ON main.event BEGIN SELECT mayHideOfRecord(\(RecordedApp.fields("NEW"))); END;
            CREATE TEMP TRIGGER answer_eventDeleted AFTER DELETE ON main.event BEGIN SELECT mayHideAnything(); END;
            CREATE TEMP TRIGGER answer_frameMoved AFTER UPDATE OF date, windowSpanID ON main.frame BEGIN SELECT mayHideAnything(); END;
            CREATE TEMP TRIGGER answer_frameDeleted AFTER DELETE ON main.frame BEGIN SELECT mayHideAnything(); END;
            CREATE TEMP TRIGGER answer_soundChanged AFTER UPDATE OF bundleID ON main.sound BEGIN SELECT mayHideOfApps(NEW.bundleID, NULL, NULL, NULL); END;
            CREATE TEMP TRIGGER answer_soundDeleted AFTER DELETE ON main.sound BEGIN SELECT mayHideAnything(); END;
            CREATE TEMP TRIGGER answer_conversationChanged AFTER UPDATE OF app ON main.conversation BEGIN SELECT mayHideOfApps(NEW.app, NULL, NULL, NULL); END;
            CREATE TEMP TRIGGER answer_markerDeleted AFTER DELETE ON main.marker BEGIN SELECT mayHideAnything(); END;
            CREATE TEMP TRIGGER answer_deletedPeriod AFTER INSERT ON main.deletedPeriod BEGIN SELECT mayHideAnything(); END;
            """
        )
        // SQLite opens a tree of times with statements of its own, which read its tables
        // directly. Both are opened here, and stay open.
        for tree in ["spanTime", "soundTime"] { _ = try database.query("SELECT id FROM \(tree) LIMIT 1") { _ in } }
        database.authorize(Self.allows)
    }

    private func isExcluded(_ identifier: String?) -> Bool { gathered?.isExcluded(identifier) ?? false }

    // MARK: Definitions

    /// The kinds of span whose times hide something else than their own row.
    private static let timedKinds = "'\(SpanRecord.windowKind)', '\(AudioStateSource.inputUseKind)', '\(AudioStateSource.outputUseKind)'"

    /// A table that says of what app a row is, the columns it says that by, and the SQL that
    /// holds for a row that is hidden.
    private struct Rule: Sendable {
        let table: String
        let columns: String
        let hides: @Sendable (_ row: String) -> String
    }

    private static let rules = [
        Rule(table: "span", columns: "kind, identifier, value, startDate, endDate") { row in
            """
            (\(RecordedApp.sql(mentionedIn: row)) OR \(RecordedApp.sql(tellingOfExclusion: row)) OR (\(row).kind = '\(SpanRecord.speechKind)'
                AND \(row).identifier IN ('\(SoundTrack.microphone.kind)', '\(SoundTrack.mixed.kind)') AND soundHeldExcludedApp(\(row).startDate, \(row).endDate)))
            """
        },
        Rule(table: "event", columns: "kind, identifier, value") { RecordedApp.sql($0) },
        Rule(table: "frame", columns: "date, windowSpanID") { "(screenHeldExcludedApp(\($0).date) OR isWindowOfExcludedApp(\($0).windowSpanID))" },
        Rule(table: "sound", columns: "bundleID") { "isExcludedApp(\($0).bundleID)" },
        Rule(table: "conversation", columns: "app") { "isExcludedApp(\($0).app)" },
    ]

    /// A row about a span or an event, which `spanID` or `eventID` names, goes with it: it is
    /// hidden by the same rule as the record.
    private static func rows(ofRecordsIn table: String) -> String {
        let hides = { (table: String) in rules.first { $0.table == table }!.hides("record") }
        return """
        SELECT * FROM main.\(table) AS item
        WHERE NOT EXISTS (SELECT 1 FROM main.span AS record WHERE record.id = item.spanID AND \(hides("span")))
            AND NOT EXISTS (SELECT 1 FROM main.event AS record WHERE record.id = item.eventID AND \(hides("event")))
        """
    }

    /// The permitted rows of each table that says of what app its rows are.
    private static let definitions: [(name: String, rows: String)] = rules.map { rule in
        (rule.table, "SELECT * FROM main.\(rule.table) AS item WHERE NOT \(rule.hides("item"))")
    } + [
        ("interaction", rows(ofRecordsIn: "interaction")),
        ("interactionParticipant", rows(ofRecordsIn: "interactionParticipant")),
        ("importOrigin", rows(ofRecordsIn: "importOrigin")),
    ] + indexed.flatMap { index, table in
        // A name of a `WITH` clause has no index to name, so the index is named inside.
        rules.filter { $0.table == table }.map { rule in
            (name(of: index), "SELECT * FROM main.\(table) AS item INDEXED BY \(index) WHERE NOT \(rule.hides("item"))")
        }
    }

    /// The indexes that queries name, each with its table.
    private static let indexed = ["span_reading": "span", "span_frontWindow": "span", "span_windowApplication": "span"]
    private static func name(of index: String) -> String { "by_\(index)" }

    private static let defined = Set(definitions.map(\.name))
    private static let clause = definitions.map { "\($0.name) AS NOT MATERIALIZED (\($0.rows))" }.joined(separator: ",\n")

    /// The tables that do not say of what app a row is. Texts, pictures and files are found
    /// through the rows above. `spanTime` and `soundTime` hold only the times of spans and
    /// sounds and are always joined to them.
    private static let open: Set<String> = [
        "chunk", "deletedPeriod", "device", "deviceAlias", "entry", "entryUse", "framePicture", "importSegment", "interactionLabel", "json_each", "marker",
        "passage", "passageHash", "passageText", "passageTextBlock", "picture", "reading", "readingHash", "readingLayout", "readingLayoutBlock",
        "readingPassage", "recentEntryUse", "site", "soundFile", "soundTime", "soundWindow", "spanTime",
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
        default: return false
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

    /// Forgets everything that was read from changes that are undone.
    func forget() {
        forgetTimes()
        changedText = nil
        revision.advance()
    }

    /// Records were deleted. An answer may hold some of them still, and what was worked out
    /// of the text may say when they were shown.
    func recordsWereDeleted() {
        revision.advance()
        changedText = nil
    }

    /// Forgets the times of the lists that `isForgotten` names, gathered or being gathered; of
    /// every list when it names none.
    private func forgetTimes(of isForgotten: (Permission) -> Bool = { _ in true }) {
        if let gathered, isForgotten(gathered) { self.gathered = nil }
        kept.removeAll(where: isForgotten)
        pendings.removeAll { isForgotten($0.permission) }
    }

    /// What whoever asks is permitted. `nil` for who reads every row.
    func permission() throws -> Permission? {
        guard let apps = Library.hiddenApps else { return nil }
        try bringUpToDate(for: apps)
        return gathered
    }

    /// Gathers what is left for a statement, at most a part's records while the library is
    /// held: a call gathers its times in parts before its statements need them, and they are
    /// left to gather here only after a change of them, which refuses the call's answer anyway.
    private func bringUpToDate(for apps: ExcludedApps) throws {
        let start = readCount
        while true {
            let left = Library.permittedPartSize - (readCount - start)
            guard left > 0 else { throw Library.PermittedTextChanged() }
            if try gatherPart(for: apps, size: left) { return }
        }
    }

    /// How many records the gatherings read, which bounds what one statement gathers.
    private var readCount = 0

    /// What is being gathered, a part at a time: the records of the excluded apps, each app
    /// by its bundle identifier as recorded, then the uses of sound by their processes.
    private struct Gathering {
        let permission: Permission
        /// The stretches whose records were deleted: nothing vouches for what is left of them.
        let deleted: [(start: Double, end: Double)]
        var apps: [String]
        var processes: [String]
        var lastRow = Int64.min
        var screenTime: [(start: Double, end: Double)] = []
        var soundTime: [(start: Double, end: Double)] = []
    }

    /// What is being gathered, for each of the lists worked on last, the one worked on last at
    /// the end (`makeRoom()`).
    private var pendings: [Gathering] = []

    /// Drops the times kept and the gatherings that were used longest ago, beyond the two used
    /// last, but none used in the last `inUse`: the calls in flight take turns, however many
    /// lists they are for, and each finishes its own.
    private func makeRoom() {
        let now = ContinuousClock.now
        func isIdle(_ permission: Permission) -> Bool { permission.lastUse.duration(to: now) > inUse }
        while kept.count > 2, isIdle(kept[0]) { kept.removeFirst() }
        while pendings.count > 2, isIdle(pendings[0].permission) { pendings.removeFirst() }
    }

    /// How long a list's times stay after their last use: longer than a call goes between two
    /// of its statements.
    var inUse: Duration = .seconds(10)

    /// How many gatherings began, by which a caller tells that a change of the times made its
    /// own begin again.
    private(set) var gatheringsBegun = 0

    /// Reads a part of the times of the excluded apps, at most `size` records, for the apps
    /// that `Library.hiddenApps` names. Whether they are all gathered.
    func gatherPart(size: Int) throws -> Bool {
        guard let apps = Library.hiddenApps else { return true }
        return try gatherPart(for: apps, size: size)
    }

    private func gatherPart(for apps: ExcludedApps, size: Int) throws -> Bool {
        if let index = kept.lastIndex(where: { $0.apps == apps }) {
            let found = kept.remove(at: index)
            found.lastUse = .now
            kept.append(found)
            gathered = found
            return true
        }
        gathered = nil
        try Library.$hiddenApps.withValue(nil) {
            guard var work = pendings.last(where: { $0.permission.apps == apps }) else {
                // Gathered also for no excluded app, which an agent cannot tell from some: the
                // time after a deletion is hidden all the same.
                let permission = Permission(apps: apps)
                // Which of the apps and processes the records name are excluded, by the indexes
                // of each: a few hundred names at most.
                let named = try database.query(Library.recordedApplications(in: "span")) { $0.text(0) }
                let processes = try database.query(
                    """
                    WITH RECURSIVE recorded(identifier) AS (
                        SELECT MIN(identifier) FROM span INDEXED BY span_soundUse WHERE kind IN (\(Self.useKinds))
                        UNION ALL
                        SELECT (SELECT MIN(identifier) FROM span INDEXED BY span_soundUse WHERE kind IN (\(Self.useKinds)) AND identifier > recorded.identifier)
                        FROM recorded WHERE identifier IS NOT NULL
                    )
                    SELECT identifier FROM recorded WHERE identifier IS NOT NULL
                    """
                ) { $0.text(0) }
                // Deleting old recordings takes along, up to a time, what says when an excluded app was
                // on screen or used sound. A picture or a sentence from just before it can stay, and no
                // recorded end is less certain than a checkpoint of the log, so nothing vouches for
                // those until that much later.
                let deleted = try database.query("SELECT startDate, endDate FROM deletedPeriod") {
                    (start: $0.double(0), end: $0.double(1) + ActivityRecorder.checkpointInterval)
                }
                pendings.append(Gathering(
                    permission: permission, deleted: deleted, apps: named.filter { permission.isExcluded($0) }, processes: processes.filter { permission.isExcluded($0) }
                ))
                gatheringsBegun += 1
                makeRoom()
                return
            }
            // The records of an app, by the index of the apps they name: its windows say when it
            // was on screen, its uses of sound when it used sound.
            if let app = work.apps.first {
                let rows = try database.query(
                    """
                    SELECT id, kind, startDate, endDate, resolution FROM span INDEXED BY span_bundleID
                    WHERE json_extract(value, '$.bundleID') = ?1 AND id > ?2 ORDER BY id LIMIT ?3
                    """, [app, work.lastRow, min(size, Int(Int32.max))]
                ) { (id: $0.integer(0), kind: $0.text(1), start: $0.double(2), end: $0.isNull(3) ? Double.infinity : $0.double(3), resolution: $0.double(4)) }
                for row in rows {
                    if row.kind == SpanRecord.windowKind {
                        work.screenTime.append((row.start, row.end))
                        work.permission.windows.insert(row.id)
                    } else if Self.useKindSet.contains(row.kind) {
                        work.soundTime.append((row.start - row.resolution, row.end + row.resolution))
                    }
                }
                readCount += rows.count
                if rows.count < size { work.apps.removeFirst(); work.lastRow = .min } else { work.lastRow = rows.last!.id }
            } else if let process = work.processes.first {
                // A process that names no app of its own is of the app it names by its identifier.
                let rows = try database.query(
                    """
                    SELECT id, kind, identifier, json_extract(value, '$.bundleID'), startDate, endDate, resolution FROM span INDEXED BY span_soundUse
                    WHERE kind IN (\(Self.useKinds)) AND identifier = ?1 AND id > ?2 ORDER BY id LIMIT ?3
                    """, [process, work.lastRow, min(size, Int(Int32.max))]
                ) { row in
                    let names = RecordedApp.names(kind: row.text(1), identifier: row.optionalText(2), bundleID: row.optionalText(3), others: [])
                    return (id: row.integer(0), isExcluded: names.contains(where: work.permission.isExcluded),
                            start: row.double(4) - row.double(6), end: row.isNull(5) ? Double.infinity : row.double(5) + row.double(6))
                }
                work.soundTime += rows.filter(\.isExcluded).map { ($0.start, $0.end) }
                readCount += rows.count
                if rows.count < size { work.processes.removeFirst(); work.lastRow = .min } else { work.lastRow = rows.last!.id }
            } else {
                func stretches(_ times: [(start: Double, end: Double)]) -> Stretches {
                    var stretches = Stretches()
                    for time in (times + work.deleted).sorted(by: { $0.start < $1.start }) { stretches.add(from: time.start, to: time.end) }
                    return stretches
                }
                work.permission.screenTime = stretches(work.screenTime)
                work.permission.soundTime = stretches(work.soundTime)
                pendings.removeAll { $0.permission === work.permission }
                kept.removeAll { $0.apps == apps }
                work.permission.lastUse = .now
                kept.append(work.permission)
                makeRoom()
                gathered = work.permission
                return
            }
            if let index = pendings.firstIndex(where: { $0.permission === work.permission }) {
                pendings.remove(at: index)
                work.permission.lastUse = .now
                pendings.append(work)
            }
        }
        return gathered?.apps == apps
    }

    /// The kinds of a use of sound by a process.
    private static let useKinds = "'\(AudioStateSource.inputUseKind)', '\(AudioStateSource.outputUseKind)'"
    private static let useKindSet: Set<String> = [AudioStateSource.inputUseKind, AudioStateSource.outputUseKind]
}

/// Counts the writes after which an answer that was made before may hold what may not be
/// given any more, and keeps the latest of them with the apps they name: a record that is
/// changed or deleted, or a time of an app's window or sound that is recorded or changed. A
/// write names apps when it hides only what is of them or at their times; one that can hide
/// anything names none. Whether an answer still holds is asked with the excluded apps that it
/// was made for, so that it does not depend on who read the library last.
nonisolated final class AnswerRevision: Sendable {
    private struct State {
        var count = 0
        /// The latest writes, each with its count and the apps it names; `nil` for any app.
        var writes: [(count: Int, apps: [String]?)] = []
    }

    private let state = Mutex(State())
    /// How many writes are kept at least. An answer made before the oldest kept is refused.
    private static let kept = 4_096

    var current: Int { state.withLock { $0.count } }

    /// A write that can hide anything.
    func advance() { note(apps: nil) }

    /// A write that can hide only what is of the apps, or at their times; `nil` for any app.
    func note(apps: [String]?) {
        state.withLock { state in
            state.count += 1
            state.writes.append((state.count, apps))
            if state.writes.count > Self.kept * 2 { state.writes.removeFirst(state.writes.count - Self.kept) }
        }
    }

    /// Whether nothing written since `revision` can hide what an answer for the excluded apps holds.
    func holds(_ revision: Int, for excluded: ExcludedApps) -> Bool {
        state.withLock { Self.holds(revision, for: excluded, in: $0) }
    }

    private static func holds(_ revision: Int, for excluded: ExcludedApps, in state: State) -> Bool {
        guard revision < state.count else { return revision == state.count }
        guard let first = state.writes.first, first.count <= revision + 1 else { return false }
        return state.writes.drop(while: { $0.count <= revision }).allSatisfy { write in
            write.apps.map { !$0.contains(where: excluded.isExcluded) } ?? false
        }
    }

    /// Does a transfer only while every answer holds. Only an immediate transfer belongs
    /// inside: a change of the library waits for it.
    func ifHolds<T: Sendable>(_ answers: [(revision: Int, excluded: ExcludedApps)], _ transfer: () -> T?) -> T? {
        state.withLock { state in answers.allSatisfy { Self.holds($0.revision, for: $0.excluded, in: state) } ? transfer() : nil }
    }
}
