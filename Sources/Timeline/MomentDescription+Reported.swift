import Foundation

/// What macOS reported of the user's devices at a moment, as rows of the moment's info:
/// each says the device and that macOS reported it, so that nothing reported reads as
/// recorded by the app.
extension MomentDescription {
    /// The words after the time of every reported row.
    static let reportedSource = "Reported by macOS"

    /// The states that held at the moment, then what happened within the reach, in order.
    static func reported(in moment: MomentRecord, time: (Date) -> String, since: (SpanRecord) -> String) -> [Detail] {
        var rows: [Detail] = []
        for span in moment.spans where span.isImported {
            guard let text = text(ofSpan: span) else { continue }
            let when = span.kind == SpanRecord.interactionKind ? time(span.startDate) : since(span)
            rows.append(Detail(label: deviceName(moment.devices[span.deviceID]), value: text, detail: "\(when) · \(reportedSource)"))
        }
        for event in moment.events where event.isImported {
            guard let text = text(ofEvent: event) else { continue }
            rows.append(Detail(
                label: deviceName(moment.devices[event.deviceID]), value: text, detail: "\(time(event.date)) · \(reportedSource)"
            ))
        }
        return rows
    }

    /// The device as the user knows it: the name they gave it, this Mac, or what the system
    /// says it is.
    static func deviceName(_ device: DeviceRecord?) -> String {
        guard let device else { return "Unknown Device" }
        if let label = device.label { return label }
        // The Mac the app records on is the one with a hardware identifier.
        if device.identifier != nil { return "This Mac" }
        return platformName(device.platform)
    }

    /// The kind of device, in the words Apple uses for it.
    static func platformName(_ platform: String?) -> String {
        switch platform {
        case "iPhone": "iPhone"
        case "iPad": "iPad"
        case "MacDesktop", "MacPortable": "Mac"
        case "TV": "Apple TV"
        case "Watch": "Apple Watch"
        case "HomePod": "HomePod"
        case "Vision": "Apple Vision Pro"
        case "HomeAccessory": "Home Accessory"
        default: "Unknown Device"
        }
    }

    private static func decode<T: Decodable>(_ type: T.Type, _ value: String) -> T? {
        try? JSONDecoder().decode(type, from: Data(value.utf8))
    }

    private static func text(ofSpan span: SpanRecord) -> String? {
        switch span.kind {
        case SpanRecord.appFocusKind:
            guard let value = decode(AppFocusValue.self, span.value) else { return nil }
            return value.focusType == "SystemUI" ? "\(value.bundleID), a system screen, in front" : "\(value.bundleID) in front"
        case SpanRecord.nowPlayingKind:
            guard let value = decode(NowPlayingValue.self, span.value) else { return nil }
            switch (value.title, value.artist) {
            case let (title?, artist?): return "Playing “\(title)” by \(artist)"
            case let (title?, nil): return "Playing “\(title)”"
            default: return "Playing in \(value.bundleID)"
            }
        case SpanRecord.focusKind:
            guard let value = decode(FocusValue.self, span.value) else { return nil }
            // The system gives the kind of a Focus and not its name.
            return switch value.semanticType {
            case "Default": "Do Not Disturb on"
            case "Custom": "A Focus on"
            case "PersonalTime": "Personal Focus on"
            default: "\(value.semanticType) Focus on"
            }
        case SpanRecord.interactionKind:
            return decode(InteractionValue.self, span.value).map(interactionText)
        default:
            return nil
        }
    }

    private static func text(ofEvent event: EventRecord) -> String? {
        switch event.kind {
        case EventRecord.notificationKind: decode(NotificationValue.self, event.value).map { "Notification from \($0.bundleID)" }
        case SpanRecord.interactionKind: decode(InteractionValue.self, event.value).map(interactionText)
        default: nil
        }
    }

    /// Who and what, never more: the store holds no text of a message.
    private static func interactionText(_ value: InteractionValue) -> String {
        func people(_ roles: [String], handles: [String]) -> String? {
            var names = value.entities.filter { roles.contains($0.role) }.compactMap { $0.name ?? $0.identifier }
            if names.isEmpty { names = value.entities.filter { handles.contains($0.role) }.compactMap(\.identifier) }
            return names.isEmpty ? nil : names.formatted(.list(type: .and))
        }
        let app = value.bundleID.map { " in \($0)" } ?? ""
        switch value.type {
        case "INSendMessageIntent":
            if value.direction == "received", let sender = people(["sender"], handles: ["senderHandle"]) { return "Message from \(sender)\(app)" }
            if value.direction == "sent", let recipients = people(["recipients"], handles: ["recipientHandles"]) { return "Message to \(recipients)\(app)" }
            return "Message\(app)"
        case "INStartCallIntent", "INStartAudioCallIntent", "INStartVideoCallIntent":
            let who = people(["contacts", "recipients"], handles: ["contactHandles", "recipientHandles"])
            let word = value.direction == "received" ? "Call from" : value.direction == "sent" ? "Call to" : "Call with"
            return who.map { "\(word) \($0)\(app)" } ?? "Call\(app)"
        case "INPlayMediaIntent":
            let title = value.entities.first { $0.role == "items" }?.title
            return title.map { "Asked to play “\($0)”\(app)" } ?? "Asked to play\(app)"
        default:
            return "\(value.type)\(app)"
        }
    }

    /// What a source of reported activity is, for a stretch in which it could not be read.
    static func reportedSourceName(_ identifier: String) -> String? {
        switch identifier {
        case BiomeStream.appInFocus.source: "Apps on Other Devices"
        case BiomeStream.nowPlaying.source: "Now Playing"
        case BiomeStream.focusMode.source: "Focus"
        case BiomeStream.notificationUsage.source: "Notifications"
        case BiomeStream.messageHistory.source: "Messages"
        case BiomeStream.callHistory.source: "Calls"
        case BiomeStream.audioHistory.source: "Media Requests"
        case BiomeStream.interactionHistory.source: "Other Activity"
        default: nil
        }
    }
}
