import Foundation

/// The streams of the Biome store that the app reads, and what a record of each says. The
/// field numbers and the names of values are the system's own.
nonisolated enum BiomeStream: String, CaseIterable, Sendable {
    case appInFocus = "App.InFocus"
    case nowPlaying = "Media.NowPlaying"
    case focusMode = "UserFocus.ComputedMode"
    case notificationUsage = "Notification.Usage"
    case messageHistory = "Siri.Remembers.MessageHistory"
    case callHistory = "Siri.Remembers.CallHistory"
    case audioHistory = "Siri.Remembers.AudioHistory"
    case interactionHistory = "Siri.Remembers.InteractionHistory"

    /// The source of every row made from the stream.
    var source: String { Self.sourcePrefix + rawValue }

    static let sourcePrefix = "Biome."

    /// Whether this Mac's own records are read. Which app was in front on this Mac is what
    /// the app's window spans say, with more; the stream is read for the other devices only.
    var takesLocalRecords: Bool { self != .appInFocus }

    /// How long the system keeps a record of the stream, in days. A date further than
    /// this before the time a record was written means the dates are not what they were.
    var keptDays: Double {
        switch self {
        case .messageHistory, .callHistory: 365
        case .audioHistory: 180
        default: 28
        }
    }

    /// What a live, intact record says; `nil` for a record of a known version that says
    /// nothing the app keeps.
    func fact(of record: BiomeSegment.Record) throws(BiomeFormatError) -> ImportedFact? {
        let fact: ImportedFact?
        switch (self, record.dataVersion) {
        case (.appInFocus, 10): fact = try Self.appInFocus(try ProtobufMessage(record.body))
        case (.nowPlaying, 1): fact = try Self.nowPlaying(try ProtobufMessage(record.body))
        case (.focusMode, 2): fact = try Self.focusMode(try ProtobufMessage(record.body), at: record.date)
        // Version 1 holds other fields and is not a state of a Focus.
        case (.focusMode, 1): fact = nil
        case (.notificationUsage, 1): fact = try Self.notificationUsage(try ProtobufMessage(record.body))
        case (.messageHistory, 0), (.callHistory, 0), (.audioHistory, 0), (.interactionHistory, 0):
            fact = try Self.interaction(try ProtobufMessage(record.body))
        default: throw BiomeFormatError("data version \(record.dataVersion)")
        }
        // A date read by the wrong clock, or in another unit, lies far from the time the
        // record was written.
        if let fact, fact.date > record.date.addingTimeInterval(60) || fact.date < record.date.addingTimeInterval(-(keptDays + 1) * 86_400) {
            throw BiomeFormatError("a date far from the record's time")
        }
        return fact
    }

    private static func name(_ value: Int64, in names: [String], of field: String) throws(BiomeFormatError) -> String {
        // A number the system has no name for stands as an empty name in the list.
        guard value >= 0, value < names.count, !names[Int(value)].isEmpty else { throw BiomeFormatError("\(field) \(value)") }
        return names[Int(value)]
    }

    private static func text(_ string: String?) -> String? {
        string.flatMap { $0.isEmpty ? nil : SecretRedactor.redact($0) }
    }

    private static func appInFocus(_ message: ProtobufMessage) throws(BiomeFormatError) -> ImportedFact {
        let bundleID = ExcludedApps.storedIdentifier(try message.required(6, message.string)) ?? ""
        let date = Date(timeIntervalSinceReferenceDate: try message.required(4, message.double))
        guard try message.required(3, message.bool) else {
            return ImportedFact(change: .end(kind: SpanRecord.appFocusKind, identifier: bundleID, exactly: true), date: date, app: bundleID)
        }
        let displayTypes = ["Unknown", "MainDisplay", "", "", "Continuity"]
        let value = AppFocusValue(
            bundleID: bundleID, applicationVersion: try message.string(9), buildVersion: try message.string(10),
            focusType: try name(try message.required(2, message.integer), in: ["Unknown", "App", "Extension", "SystemUI"], of: "type"),
            displayType: try message.integer(13).map { value throws(BiomeFormatError) in try name(value, in: displayTypes, of: "displayType") },
            launchReason: try message.string(1), transitionReason: try message.string(14)
        )
        return ImportedFact(
            change: .begin(kind: SpanRecord.appFocusKind, identifier: bundleID, value: StateReading.encoded(value), endsOthersExactly: false),
            date: date, app: bundleID
        )
    }

    private static func nowPlaying(_ message: ProtobufMessage) throws(BiomeFormatError) -> ImportedFact {
        let bundleID = ExcludedApps.storedIdentifier(try message.required(15, message.string)) ?? ""
        let date = Date(timeIntervalSinceReferenceDate: try message.required(2, message.double))
        let states = ["Unknown", "Playing", "Paused", "Stopped", "Interrupted", "Seeking"]
        // A record that names no app says of nothing that it plays.
        guard try name(try message.required(3, message.integer), in: states, of: "playbackState") == "Playing", !bundleID.isEmpty else {
            // The system reports what plays for the device as a whole, one item at a time.
            return ImportedFact(change: .end(kind: SpanRecord.nowPlayingKind, identifier: nil, exactly: true), date: date, app: bundleID)
        }
        let outputTypes = ["Unknown", "AirPlay", "Bluetooth", "CarPlay", "BuiltIn", "Wired"]
        var outputs: [NowPlayingValue.OutputDevice] = []
        for device in try message.messages(14) {
            outputs.append(NowPlayingValue.OutputDevice(
                type: try name(try device.integer(1) ?? 0, in: outputTypes, of: "outputDevices.type"), identifier: try device.string(3)
            ))
        }
        let storeIdentifier = try message.string(11).flatMap { $0.isEmpty ? nil : $0 }
        let value = NowPlayingValue(
            bundleID: bundleID, title: text(try message.string(8)), artist: text(try message.string(5)),
            album: text(try message.string(4)), genre: text(try message.string(7)), duration: try message.integer(6).map(Double.init),
            mediaType: try message.string(10), storeIdentifier: storeIdentifier, subscriptionIdentifier: try message.string(12),
            artistIdentifier: try message.string(16), albumIdentifier: try message.string(17), outputDevices: outputs.isEmpty ? nil : outputs
        )
        return ImportedFact(
            change: .begin(kind: SpanRecord.nowPlayingKind, identifier: storeIdentifier, value: StateReading.encoded(value), endsOthersExactly: true),
            date: date, app: bundleID
        )
    }

    /// The kinds of Focus by the number the stream gives each.
    static let focusSemanticTypes = [
        "Unknown", "Custom", "Default", "Sleep", "Driving", "Exercise", "Work", "PersonalTime", "Reading", "Gaming", "Mindfulness",
        "ReduceInterruptions",
    ]

    private static func focusMode(_ message: ProtobufMessage, at date: Date) throws(BiomeFormatError) -> ImportedFact {
        let mode = try message.required(1, message.string)
        guard try message.required(2, message.bool) else {
            return ImportedFact(change: .end(kind: SpanRecord.focusKind, identifier: mode, exactly: true), date: date)
        }
        let value = FocusValue(
            semanticType: try name(try message.required(4, message.integer), in: focusSemanticTypes, of: "semanticType"),
            semanticModeIdentifier: try message.string(6),
            updateSource: try name(try message.required(5, message.integer), in: ["Unknown", "Local", "Cloud", "Paired"], of: "updateSource"),
            updateReason: try name(try message.required(3, message.integer), in: ["Unknown", "UserAction", "Scheduled", "Automation"], of: "updateReason")
        )
        return ImportedFact(
            change: .begin(kind: SpanRecord.focusKind, identifier: mode, value: StateReading.encoded(value), endsOthersExactly: false), date: date
        )
    }

    private static func notificationUsage(_ message: ProtobufMessage) throws(BiomeFormatError) -> ImportedFact {
        let bundleID = ExcludedApps.storedIdentifier(try message.required(4, message.string)) ?? ""
        let value = NotificationValue(bundleID: bundleID, usageType: Int(try message.required(3, message.integer)))
        return ImportedFact(
            change: .event(kind: EventRecord.notificationKind, identifier: try message.string(5), value: StateReading.encoded(value)),
            date: Date(timeIntervalSinceReferenceDate: try message.required(2, message.double)), app: bundleID
        )
    }

    /// The four streams of interactions have one shape: the interaction, and its entities by
    /// role. Of the JSON that an interaction and an entity carry, only the named fields are
    /// read, so that nothing else an app may put there is stored.
    private static func interaction(_ message: ProtobufMessage) throws(BiomeFormatError) -> ImportedFact {
        guard let interaction = try message.messages(1).last else { throw BiomeFormatError("field 1 is missing") }
        func object(_ json: String?) throws(BiomeFormatError) -> [String: Any] {
            guard let json, !json.isEmpty else { return [:] }
            guard let object = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else {
                throw BiomeFormatError("fields are not a JSON object")
            }
            return object
        }
        var entities: [InteractionValue.Entity] = []
        var messageIdentifier: String?
        for group in try message.messages(2) {
            let role = try group.required(1, group.string)
            for entity in try group.messages(2) {
                let fields = try object(try entity.string(4))
                let type = try entity.string(2)
                let identifier = try entity.string(1)
                if type == "Message", let identifier, !identifier.isEmpty { messageIdentifier = messageIdentifier ?? identifier }
                entities.append(InteractionValue.Entity(
                    role: role, type: type, identifier: identifier, name: text(fields["name"] as? String),
                    handleType: fields["type"] as? String, label: fields["label"] as? String, title: text(fields["title"] as? String),
                    artist: text(fields["artist"] as? String), mediaType: fields["mediaType"] as? String
                ))
            }
        }
        let start = try interaction.required(8, interaction.double)
        let direction: String? = switch try interaction.integer(6) ?? 0 {
        case 0: nil
        case 1: "received"
        case 2: "sent"
        case let other: throw BiomeFormatError("direction \(other)")
        }
        let bundleID = ExcludedApps.storedIdentifier(try interaction.string(4))
        let value = InteractionValue(
            type: try interaction.required(2, interaction.string), domain: try interaction.string(3), bundleID: bundleID,
            direction: direction, status: try interaction.integer(5).map(Int.init), groupIdentifier: try interaction.string(12),
            isGroup: try object(try interaction.string(11))["isGroup"] as? Bool, entities: entities
        )
        // Each device reports a message under an identifier of its own. What is the same on
        // all of them is the message's identifier, and without one the hash of the content
        // with the time to the second.
        let key: String
        if let messageIdentifier {
            key = "message:\(messageIdentifier)"
        } else if let hash = try interaction.integer(15), hash != 0 {
            key = "content:\(hash):\(Int64(start.rounded(.down)))"
        } else {
            key = "interaction:\(try interaction.required(1, interaction.string))"
        }
        let duration = try interaction.double(9)
        return ImportedFact(
            change: .shared(
                kind: SpanRecord.interactionKind, key: key, value: StateReading.encoded(value), duration: duration.flatMap { $0 > 0 ? $0 : nil }
            ),
            date: Date(timeIntervalSince1970: start), app: bundleID
        )
    }
}
