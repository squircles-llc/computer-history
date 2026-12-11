import Foundation

/// What macOS reported of the user's devices at a moment, as rows of the moment's info:
/// each says the device and that macOS reported it, so that nothing reported reads as
/// recorded by the app.
extension MomentDescription {
    /// The words after the time of every reported row.
    static let reportedSource = "Reported by macOS"

    /// The states that held at the moment, then what happened within the reach, in order.
    /// - Parameter appName: The name of an app by its bundle identifier.
    static func reported(
        in moment: MomentRecord, time: (Date) -> String, since: (SpanRecord) -> String, appName: (String) -> String
    ) -> [Detail] {
        var rows: [Detail] = []
        for span in moment.spans where span.isImported {
            guard let text = text(ofSpan: span, appName: appName) else { continue }
            let when = span.kind == SpanRecord.interactionKind ? time(span.startDate) : since(span)
            rows.append(Detail(label: deviceName(moment.devices[span.deviceID]), value: text, detail: "\(when) · \(reportedSource)"))
        }
        for event in moment.events where event.isImported {
            guard let text = text(ofEvent: event, appName: appName) else { continue }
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

    private static func text(ofSpan span: SpanRecord, appName: (String) -> String) -> String? {
        switch span.kind {
        case SpanRecord.appFocusKind:
            guard let value = decode(AppFocusValue.self, span.value) else { return nil }
            return value.focusType == "SystemUI" ? "\(appName(value.bundleID)), a system screen, in front" : "\(appName(value.bundleID)) in front"
        case SpanRecord.nowPlayingKind:
            guard let value = decode(NowPlayingValue.self, span.value) else { return nil }
            switch (value.title, value.artist) {
            case let (title?, artist?): return "Playing “\(title)” by \(artist)"
            case let (title?, nil): return "Playing “\(title)”"
            default: return "Playing in \(appName(value.bundleID))"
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
            return decode(InteractionValue.self, span.value).map { $0.summary(appName: appName) }
        default:
            return nil
        }
    }

    private static func text(ofEvent event: EventRecord, appName: (String) -> String) -> String? {
        switch event.kind {
        case EventRecord.notificationKind: decode(NotificationValue.self, event.value).map { "Notification from \(appName($0.bundleID))" }
        case SpanRecord.interactionKind: decode(InteractionValue.self, event.value).map { $0.summary(appName: appName) }
        default: nil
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
